#import "GTFastTouchServer.h"

#import <UIKit/UIKit.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>

#import "FBXCTestDaemonsProxy.h"
#import "XCPointerEventPath.h"
#import "XCSynthesizedEventRecord.h"

@interface GTFastTouchServer ()
@property (nonatomic, assign) int serverSocket;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) CGFloat screenMin;
@property (nonatomic, assign) CGFloat screenMax;
@property (nonatomic, assign) CGFloat screenScale;
@property (nonatomic, strong) dispatch_queue_t serverQueue;
@property (nonatomic, strong) dispatch_queue_t synthQueue;
@end

@implementation GTFastTouchServer

+ (void)load {
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
      [[GTFastTouchServer sharedServer] startOnPort:8101];
    });
  });
}

+ (instancetype)sharedServer {
  static GTFastTouchServer *instance = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[self alloc] init];
  });
  return instance;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _serverSocket = -1;
    _screenMin = 390.0;
    _screenMax = 844.0;
    _screenScale = 3.0;
    _serverQueue = dispatch_queue_create("com.gt.fasttouch.server", DISPATCH_QUEUE_SERIAL);
    _synthQueue = dispatch_queue_create("com.gt.fasttouch.synth", DISPATCH_QUEUE_SERIAL);
  }
  return self;
}

- (void)refreshScreenMetrics {
  void (^readMetrics)(void) = ^{
    CGRect bounds = [UIScreen mainScreen].bounds;
    self.screenMin = MIN(bounds.size.width, bounds.size.height);
    self.screenMax = MAX(bounds.size.width, bounds.size.height);
    self.screenScale = [UIScreen mainScreen].scale;
  };
  if ([NSThread isMainThread]) {
    readMetrics();
  } else {
    dispatch_sync(dispatch_get_main_queue(), readMetrics);
  }
}

- (void)startOnPort:(uint16_t)port {
  if (self.running) return;
  self.running = YES;

  dispatch_async(self.serverQueue, ^{
    [self refreshScreenMetrics];

    int sock = socket(AF_INET, SOCK_STREAM, 0);
    if (sock < 0) {
      self.running = NO;
      return;
    }

    int opt = 1;
    setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(port);

    if (bind(sock, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
      close(sock);
      self.running = NO;
      return;
    }

    if (listen(sock, 8) < 0) {
      close(sock);
      self.running = NO;
      return;
    }

    self.serverSocket = sock;
    NSLog(@"[GTFastTouchServer] Listening on TCP port %u (%.0fx%.0f @%.0fx)",
          port, self.screenMin, self.screenMax, self.screenScale);

    while (self.running) {
      struct sockaddr_in clientAddr;
      socklen_t clientLen = sizeof(clientAddr);
      int clientSock = accept(sock, (struct sockaddr *)&clientAddr, &clientLen);
      if (clientSock < 0) continue;

      int noDelay = 1;
      setsockopt(clientSock, IPPROTO_TCP, TCP_NODELAY, &noDelay, sizeof(noDelay));

      dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        [self handleClient:clientSock];
      });
    }
  });
}

- (void)stop {
  self.running = NO;
  if (self.serverSocket >= 0) {
    close(self.serverSocket);
    self.serverSocket = -1;
  }
}

- (void)handleClient:(int)clientSock {
  NSMutableData *buffer = [NSMutableData data];
  uint8_t chunk[4096];

  while (self.running) {
    ssize_t bytesRead = recv(clientSock, chunk, sizeof(chunk), 0);
    if (bytesRead <= 0) break;

    [buffer appendBytes:chunk length:(NSUInteger)bytesRead];

    while (YES) {
      NSData *newline = [@"\n" dataUsingEncoding:NSUTF8StringEncoding];
      NSRange range = [buffer rangeOfData:newline options:0 range:NSMakeRange(0, buffer.length)];
      if (range.location == NSNotFound) break;

      NSData *lineData = [buffer subdataWithRange:NSMakeRange(0, range.location)];
      [buffer replaceBytesInRange:NSMakeRange(0, range.location + 1) withBytes:NULL length:0];

      NSString *line = [[NSString alloc] initWithData:lineData encoding:NSUTF8StringEncoding];
      line = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
      if (line.length == 0) continue;

      NSString *reply = [self processCommand:line];
      NSData *replyData = [[reply stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
      send(clientSock, replyData.bytes, replyData.length, 0);
    }
  }

  close(clientSock);
}

/*
 * Giao thức tổng quát (không khóa cứng kích thước hay số điểm):
 * 1) PING -> PONG:GT
 * 2) INFO -> INFO;<minDim>;<maxDim>;<scale>
 * 3) PATH;<ori>;<NORM|ABS>;<finger1>;<finger2>;...
 *    - ori: 1=Portrait, 2=PortraitUpsideDown, 3=LandscapeRight, 4=LandscapeLeft
 *    - NORM: x, y nằm trong [0.0 .. 1.0], server tự nhân với kích thước thật theo ori
 *    - ABS:  x, y là tọa độ point tuyệt đối
 *    - fingerN: t0,x0,y0|t1,x1,y1|t2,x2,y2... (t tính bằng ms, tăng dần)
 */
- (NSString *)processCommand:(NSString *)line {
  if ([line isEqualToString:@"PING"]) {
    return @"PONG:GT";
  }

  if ([line isEqualToString:@"INFO"]) {
    return [NSString stringWithFormat:@"INFO;%.2f;%.2f;%.2f",
            self.screenMin, self.screenMax, self.screenScale];
  }

  if (![line hasPrefix:@"PATH;"]) {
    return @"ERR:CMD";
  }

  NSArray<NSString *> *parts = [line componentsSeparatedByString:@";"];
  if (parts.count < 4) return @"ERR:EMPTY";

  NSInteger ori = [parts[1] integerValue];
  if (ori < 1 || ori > 4) ori = 1;

  BOOL isNorm = [parts[2] isEqualToString:@"NORM"];
  BOOL isLandscape = (ori == 3 || ori == 4);
  CGFloat w = isLandscape ? self.screenMax : self.screenMin;
  CGFloat h = isLandscape ? self.screenMin : self.screenMax;

  __block BOOL success = NO;
  dispatch_sync(self.synthQueue, ^{
    @try {
      XCSynthesizedEventRecord *record =
          [[XCSynthesizedEventRecord alloc] initWithName:@"GT"
                                    interfaceOrientation:(UIInterfaceOrientation)ori];
      NSUInteger addedPaths = 0;

      for (NSUInteger i = 3; i < parts.count; i++) {
        NSString *fingerStr = parts[i];
        if (fingerStr.length == 0) continue;

        NSArray<NSString *> *waypoints = [fingerStr componentsSeparatedByString:@"|"];
        if (waypoints.count == 0) continue;

        XCPointerEventPath *path = nil;
        double lastOffset = -1.0;

        for (NSString *wp in waypoints) {
          NSArray<NSString *> *vals = [wp componentsSeparatedByString:@","];
          if (vals.count < 3) continue;

          double tSec = MAX(0.0, [vals[0] doubleValue] / 1000.0);
          CGFloat rx = [vals[1] doubleValue];
          CGFloat ry = [vals[2] doubleValue];

          CGFloat px = isNorm ? (MAX(0.0, MIN(1.0, rx)) * w) : rx;
          CGFloat py = isNorm ? (MAX(0.0, MIN(1.0, ry)) * h) : ry;

          if (!path) {
            path = [[XCPointerEventPath alloc] initForTouchAtPoint:CGPointMake(px, py) offset:tSec];
            lastOffset = tSec;
          } else {
            if (tSec <= lastOffset) tSec = lastOffset + 0.001;
            [path moveToPoint:CGPointMake(px, py) atOffset:tSec];
            lastOffset = tSec;
          }
        }

        if (path) {
          double liftOffset = MAX(lastOffset + 0.002, 0.005);
          [path liftUpAtOffset:liftOffset];
          [record addPointerEventPath:path];
          addedPaths++;
        }
      }

      if (addedPaths == 0) {
        success = NO;
        return;
      }

      NSError *error = nil;
      success = [FBXCTestDaemonsProxy synthesizeEventWithRecord:record error:&error];
      if (!success && error) {
        NSLog(@"[GTFastTouchServer] Synth error: %@", error);
      }
    } @catch (NSException *ex) {
      NSLog(@"[GTFastTouchServer] Exception: %@", ex);
      success = NO;
    }
  });

  return success ? @"OK" : @"ERR:SYNTH";
}

@end
