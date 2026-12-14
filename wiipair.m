// wiipair: pair a Nintendo Wii Remote with this Mac so Dolphin can use it.
// Usage: wiipair --help, man wiipair.
//
// The pairing method follows Dolphin's WiimotePair app
// (https://github.com/dolphin-emu/WiimotePair, GPL-2.0-or-later): when the
// remote's red SYNC button is used, its PIN is the Mac's Bluetooth address in
// reverse, handed to bluetoothd as raw bytes through private IOBluetooth calls.
//
// Build with the Makefile next to this file (clang + macOS SDK, no Swift).
//
// Copyright 2026 gianzellweger
// SPDX-License-Identifier: GPL-2.0-or-later
#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <CoreBluetooth/CoreBluetooth.h>
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <unistd.h>

#define WIIPAIR_VERSION "1.0"

enum { EXIT_PAIRED = 0, EXIT_FAILED = 1, EXIT_USAGE = 2, EXIT_NO_BLUETOOTH = 3 };

// Private IOBluetooth interfaces, as used by WiimotePair.
@protocol WPCoordinator
+ (id)sharedInstance;
- (void)pairPeer:(id)peer forType:(NSUInteger)type withKey:(NSNumber *)key;
@end
@interface IOBluetoothDevice (WPPrivate)
- (id)classicPeer;
@end
@interface IOBluetoothDevicePair (WPPrivate)
- (void)setUserDefinedPincode:(BOOL)enabled;
- (NSUInteger)currentPairingType;
@end

static BOOL gVerbose = NO;
static FILE *gErr;   // the real stderr: fd 2 is silenced unless --verbose, as IOBluetooth logs noise there

static void say(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void say(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    printf("%s\n", s.UTF8String);
    fflush(stdout);
}
static void complain(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void complain(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    fprintf(gErr, "wiipair: %s\n", s.UTF8String);
    fflush(gErr);
}
#define debug(...) do { if (gVerbose) say(__VA_ARGS__); } while (0)

static void shortUsage(void) {
    fputs("usage: wiipair [-v] [-t seconds] [-a address]\n"
          "       wiipair -l\n"
          "Try 'wiipair --help' for more.\n", gErr);
}

static void usage(FILE *f) {
    fputs("usage: wiipair [-v] [-t seconds] [-a address]\n"
          "       wiipair -l\n"
          "\n"
          "Pair a Wii Remote with this Mac so Dolphin can use it. Start wiipair, then\n"
          "press the red SYNC button under the remote's battery cover once.\n"
          "\n"
          "  -a, --address ADDR     pair only the remote with this address (00:1E:35:12:34:56)\n"
          "  -t, --timeout SECONDS  how long to look for a remote (default 120)\n"
          "  -l, --list             list the Wii Remotes paired with this Mac, then exit\n"
          "  -v, --verbose          show every Bluetooth device seen and each pairing step\n"
          "  -h, --help             show this help\n"
          "  -V, --version          show the version\n"
          "\n"
          "Exit status: 0 paired, 1 no remote found or pairing failed, 2 bad usage,\n"
          "3 Bluetooth off or not allowed. More in: man wiipair\n", f);
}

static NSString *errText(IOReturn r) { return [NSString stringWithFormat:@"%s (0x%x)", mach_error_string(r), (unsigned)r]; }
static NSString *addr(IOBluetoothDevice *d) {
    return [d.addressString.uppercaseString stringByReplacingOccurrencesOfString:@"-" withString:@":"];
}
// Also matches the Wii Remote Plus, which calls itself "Nintendo RVL-CNT-01-TR".
static BOOL isWiiRemote(IOBluetoothDevice *d) { return [d.name containsString:@"RVL-CNT-01"]; }
static void spin(double s) { [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:s]]; }

static BOOL parseAddress(const char *text, BluetoothDeviceAddress *out) {
    NSString *s = @(text);
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"^[0-9A-Fa-f]{2}([:-][0-9A-Fa-f]{2}){5}$" options:0 error:nil];
    if ([re numberOfMatchesInString:s options:0 range:NSMakeRange(0, s.length)] != 1) return NO;
    s = [s stringByReplacingOccurrencesOfString:@":" withString:@"-"];
    return IOBluetoothNSStringToDeviceAddress(s, out) == kIOReturnSuccess;
}

@interface Pairer : NSObject <CBCentralManagerDelegate, IOBluetoothDeviceInquiryDelegate>
@property CBManagerState state;
@property BOOL inquiryRunning, finished, hasWanted;
@property BluetoothDeviceAddress wanted;
@property IOReturn result;
@property (strong) IOBluetoothDevice *remote;
@property (strong) IOBluetoothDevicePair *pair;
@property (strong) NSMutableSet<NSString *> *reported;
@end

@implementation Pairer
- (instancetype)init {
    if ((self = [super init])) { _reported = [NSMutableSet new]; _state = CBManagerStateUnknown; }
    return self;
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)cm { self.state = cm.state; }

- (void)consider:(IOBluetoothDevice *)d inquiry:(IOBluetoothDeviceInquiry *)q {
    if (self.pair) return;
    NSString *key = [NSString stringWithFormat:@"%@|%@", d.addressString, d.name ?: @""];
    BOOL first = ![self.reported containsObject:key];
    [self.reported addObject:key];
    if (first) debug(@"seen %@  %@", addr(d), d.name ?: @"(name not known yet)");
    if (!isWiiRemote(d)) return;
    if (self.hasWanted) {
        BluetoothDeviceAddress w = self.wanted;
        if (memcmp([d getAddress]->data, w.data, 6) != 0) {
            if (first) say(@"Skipping %@: not the address given with --address.", addr(d));
            return;
        }
    }
    if (d.isPaired) {
        if (first) say(@"Skipping %@: already paired with this Mac. To pair it again, remove it under System Settings > Bluetooth first.", addr(d));
        return;
    }

    [q stop];
    self.remote = d;
    say(@"Found %@ (%@), pairing...", d.name, addr(d));
    self.pair = [IOBluetoothDevicePair pairWithDevice:d];
    self.pair.delegate = self;
    // Private: makes bluetoothd always ask the delegate for the PIN.
    if ([self.pair respondsToSelector:@selector(setUserDefinedPincode:)]) [self.pair setUserDefinedPincode:YES];
    IOReturn r = [self.pair start];
    if (r != kIOReturnSuccess) [self finish:r];
}
- (void)deviceInquiryDeviceFound:(IOBluetoothDeviceInquiry *)q device:(IOBluetoothDevice *)d { [self consider:d inquiry:q]; }
- (void)deviceInquiryDeviceNameUpdated:(IOBluetoothDeviceInquiry *)q device:(IOBluetoothDevice *)d devicesRemaining:(uint32_t)n { [self consider:d inquiry:q]; }
- (void)deviceInquiryComplete:(IOBluetoothDeviceInquiry *)q error:(IOReturn)e aborted:(BOOL)a { self.inquiryRunning = NO; }

- (void)finish:(IOReturn)r {
    if (self.finished) return;   // bluetoothd can report a failure twice
    self.finished = YES;
    self.result = r;
}

// IOBluetoothDevicePairDelegate
- (void)devicePairingStarted:(id)sender { debug(@"pairing started"); }
- (void)devicePairingConnecting:(id)sender { debug(@"connecting"); }
- (void)devicePairingUserConfirmationRequest:(id)sender numericValue:(BluetoothNumericValue)v {
    debug(@"unexpected confirmation request (%u); a Wii Remote should ask for a PIN", v);
}
- (void)devicePairingPINCodeRequest:(id)sender {
    IOBluetoothDevicePair *pair = sender;
    IOBluetoothDevice *device = [pair device];
    BluetoothDeviceAddress host;
    IOBluetoothNSStringToDeviceAddress([IOBluetoothHostController defaultController].addressAsString, &host);
    BluetoothPINCode code;
    memset(&code, 0, sizeof code);
    for (int i = 0; i < 6; i++) code.data[i] = host.data[5 - i];   // SYNC button: the Mac's address reversed
    debug(@"PIN requested, answering with the Mac's address reversed: %02X %02X %02X %02X %02X %02X",
          code.data[0], code.data[1], code.data[2], code.data[3], code.data[4], code.data[5]);

    // replyPINCode:PINCode: would turn the raw bytes into a string first, so hand
    // them to bluetoothd directly, as WiimotePair does.
    Class coordClass = NSClassFromString(@"IOBluetoothCoreBluetoothCoordinator");
    id coord = [(id)coordClass respondsToSelector:@selector(sharedInstance)] ? [(id)coordClass sharedInstance] : nil;
    if (coord && [coord respondsToSelector:@selector(pairPeer:forType:withKey:)]
        && [device respondsToSelector:@selector(classicPeer)] && [pair respondsToSelector:@selector(currentPairingType)]) {
        uint64_t key = 0;
        memcpy(&key, code.data, sizeof key);
        [coord pairPeer:[device classicPeer] forType:[pair currentPairingType] withKey:@(key)];
    } else {
        debug(@"private pairing call missing on this macOS, falling back to replyPINCode");
        [pair replyPINCode:6 PINCode:&code];
    }
}
- (void)devicePairingFinished:(id)sender error:(IOReturn)e {
    debug(@"pairing finished: %@", e == kIOReturnSuccess ? @"ok" : errText(e));
    [self finish:e];
}
@end

static int listRemotes(void) {
    int n = 0;
    for (IOBluetoothDevice *d in [IOBluetoothDevice pairedDevices]) {
        if (!isWiiRemote(d)) continue;
        say(@"%@  %@  %@", addr(d), d.name, d.isConnected ? @"connected" : @"not connected");
        n++;
    }
    if (n == 0) say(@"No Wii Remotes are paired with this Mac.");
    return 0;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        gErr = stderr;
        double timeout = 120;
        BOOL list = NO, hasWanted = NO;
        BluetoothDeviceAddress wanted;
        memset(&wanted, 0, sizeof wanted);

        static const struct option options[] = {
            {"address", required_argument, NULL, 'a'},
            {"timeout", required_argument, NULL, 't'},
            {"list", no_argument, NULL, 'l'},
            {"verbose", no_argument, NULL, 'v'},
            {"help", no_argument, NULL, 'h'},
            {"version", no_argument, NULL, 'V'},
            {NULL, 0, NULL, 0}};
        int c;
        while ((c = getopt_long(argc, argv, "a:t:lvhV", options, NULL)) != -1) {
            switch (c) {
            case 'a':
                if (!parseAddress(optarg, &wanted)) {
                    complain(@"not a Bluetooth address: %s (expected six hex pairs, e.g. 00:1E:35:12:34:56)", optarg);
                    return EXIT_USAGE;
                }
                hasWanted = YES;
                break;
            case 't': {
                char *end;
                errno = 0;
                long v = strtol(optarg, &end, 10);
                if (errno || *end || end == optarg || v < 1 || v > 3600) {
                    complain(@"--timeout takes whole seconds from 1 to 3600, not \"%s\"", optarg);
                    return EXIT_USAGE;
                }
                timeout = v;
                break;
            }
            case 'l': list = YES; break;
            case 'v': gVerbose = YES; break;
            case 'h': usage(stdout); return 0;
            case 'V': printf("wiipair %s\n", WIIPAIR_VERSION); return 0;
            default: shortUsage(); return EXIT_USAGE;
            }
        }
        if (optind < argc) {
            complain(@"unexpected argument \"%s\"", argv[optind]);
            shortUsage();
            return EXIT_USAGE;
        }

        if (!gVerbose) {   // keep IOBluetooth's own log lines off the terminal
            gErr = fdopen(dup(STDERR_FILENO), "w");
            int null = open("/dev/null", O_WRONLY);
            dup2(null, STDERR_FILENO);
            close(null);
        }

        if (list) return listRemotes();

        Pairer *p = [Pairer new];
        p.hasWanted = hasWanted;
        p.wanted = wanted;
        __attribute__((objc_precise_lifetime)) CBCentralManager *cm = [[CBCentralManager alloc] initWithDelegate:p queue:nil];
        for (int i = 0; i < 40 && (p.state == CBManagerStateUnknown || p.state == CBManagerStateResetting); i++) spin(0.25);
        switch (p.state) {
        case CBManagerStatePoweredOn: break;
        case CBManagerStatePoweredOff:
            complain(@"Bluetooth is off. Turn it on and try again.");
            return EXIT_NO_BLUETOOTH;
        case CBManagerStateUnauthorized:
            complain(@"this terminal app may not use Bluetooth. Allow it under System Settings > Privacy & Security > Bluetooth.");
            return EXIT_NO_BLUETOOTH;
        default:
            complain(@"Bluetooth is not available (state %ld).", (long)p.state);
            return EXIT_NO_BLUETOOTH;
        }

        IOBluetoothDeviceInquiry *inquiry = [IOBluetoothDeviceInquiry inquiryWithDelegate:p];
        inquiry.searchType = kIOBluetoothDeviceSearchClassic;
        inquiry.inquiryLength = 4;
        inquiry.updateNewDeviceNames = YES;
        say(@"Press the red SYNC button under the Wii Remote's battery cover (looking for %d s)...", (int)timeout);
        NSDate *scanUntil = [NSDate dateWithTimeIntervalSinceNow:timeout];
        while (!p.pair && scanUntil.timeIntervalSinceNow > 0) {
            if (!p.inquiryRunning) {
                [inquiry clearFoundDevices];   // so a remote seen in an earlier round is reported again
                IOReturn r = [inquiry start];
                if (r == kIOReturnSuccess) p.inquiryRunning = YES;
                else { debug(@"could not start a scan: %@", errText(r)); spin(1); }
            }
            spin(0.25);
        }
        if (!p.pair) {
            [inquiry stop];
            complain(@"no unpaired Wii Remote found within %d s. Press SYNC while wiipair is running; the remote stays visible for about 20 s.", (int)timeout);
            return EXIT_FAILED;
        }

        NSDate *pairUntil = [NSDate dateWithTimeIntervalSinceNow:60];
        while (!p.finished && pairUntil.timeIntervalSinceNow > 0) spin(0.25);
        [p.pair stop];
        if (!p.finished) {
            complain(@"pairing did not finish within 60 s.");
            return EXIT_FAILED;
        }
        if (p.result != kIOReturnSuccess) {
            complain(@"pairing failed: %@", errText(p.result));
            complain(@"restart Bluetooth with \"sudo pkill bluetoothd\" (or restart the Mac), then run wiipair again.");
            return EXIT_FAILED;
        }

        say(@"Paired %@.", addr(p.remote));
        for (int i = 0; i < 20 && !p.remote.isConnected; i++) spin(0.25);
        if (p.remote.isConnected)
            say(@"Connected. Dolphin picks it up when the Wii Remote is set to Real Wii Remote.");
        else
            say(@"Not connected yet: press any button on the remote to connect it.");
        return EXIT_PAIRED;
    }
}
