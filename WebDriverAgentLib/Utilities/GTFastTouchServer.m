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
    _serverQueue = dispatch_queue_create("com.gt.fasttouch.server", DISPATCH_QUEUE_SERIAL);
    _synthQueue = dispatch_queue_create("com.gt.fasttouch.synth", DISPATCH_QUEUE_SERIAL);
  }
  return self;
}

- (void)startOnPort:(uint16_t)port {
  if (self.running) return;
  self.running = YES;

  dispatch_async(self.serverQueue, ^{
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
    NSLog(@"[GTFastTouchServer] Listening on TCP port %u", port);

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
  uint8_t chunk[2048];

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
 * Giao thức lệnh TCP (kết thúc mỗi lệnh bằng \n):
 * - PING -> PONG:GT
 * - MULTI;sx1,sy1,ex1,ey1,durMs1,holdMs1;sx2,sy2,ex2,ey2,durMs2,holdMs2... -> OK
 */
- (NSString *)processCommand:(NSString *)line {
  if ([line isEqualToString:@"PING"]) {
    return @"PONG:GT";
  }

  if (![line hasPrefix:@"MULTI;"]) {
    return @"ERR:CMD";
  }

  NSArray<NSString *> *parts = [line componentsSeparatedByString:@";"];
  if (parts.count < 2) return @"ERR:EMPTY";

  __block BOOL success = NO;
  dispatch_sync(self.synthQueue, ^{
    XCSynthesizedEventRecord *record = [[XCSynthesizedEventRecord alloc] initWithName:@"GTFastTouch"];
    NSUInteger addedPaths = 0;

    for (NSUInteger i = 1; i < parts.count; i++) {
      NSArray<NSString *> *nums = [parts[i] componentsSeparatedByString:@","];
      if (nums.count < 6) continue;

      CGFloat sx = [nums[0] doubleValue];
      CGFloat sy = [nums[1] doubleValue];
      CGFloat ex = [nums[2] doubleValue];
      CGFloat ey = [nums[3] doubleValue];
      double durSec = MAX(0.005, [nums[4] doubleValue] / 1000.0);
      double holdSec = MAX(0.0, [nums[5] doubleValue] / 1000.0);

      XCPointerEventPath *path = [[XCPointerEventPath alloc] initForTouchAtPoint:CGPointMake(sx, sy) offset:0.0];
      double offset = 0.0;

      if (fabs(ex - sx) > 0.5 || fabs(ey - sy) > 0.5) {
        offset += durSec;
        [path moveToPoint:CGPointMake(ex, ey) atOffset:offset];
      } else {
        offset += durSec;
      }

      if (holdSec > 0.0) {
        offset += holdSec;
      }

      [path liftUpAtOffset:offset];
      [record addPointerEventPath:path];
      addedPaths++;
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
  });

  return success ? @"OK" : @"ERR:SYNTH";
}

@end
