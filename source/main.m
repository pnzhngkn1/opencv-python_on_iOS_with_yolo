#define PY_SSIZE_T_CLEAN
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>
#include <Python.h>
#include <stdio.h>
#include <stdarg.h>
#include <string.h>

#pragma mark - Logging & paths

static NSString *cv_documents_dir(void) {
    return [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
}

static NSString *cv_models_dir(void) {
    return [cv_documents_dir() stringByAppendingPathComponent:@"models"];
}

static void cvlog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *path = [cv_documents_dir() stringByAppendingPathComponent:@"camview.log"];
    NSString *line = [NSString stringWithFormat:@"[%.3f] %@\n", CFAbsoluteTimeGetCurrent(), msg];
    FILE *f = fopen(path.UTF8String, "a");
    if (f) {
        fputs(line.UTF8String, f);
        fclose(f);
    }
    NSLog(@"CamView: %@", msg);
}

static void cvlog_reset(void) {
    NSString *path = [cv_documents_dir() stringByAppendingPathComponent:@"camview.log"];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

#pragma mark - Embedded Python bridge

static BOOL g_py_ready = NO;
static PyObject *g_load_fn = NULL;
static PyObject *g_detect_fn = NULL;

static void cv_py_log_error(NSString *where) {
    if (!PyErr_Occurred()) return;
    PyObject *ptype = NULL, *pvalue = NULL, *ptraceback = NULL;
    PyErr_Fetch(&ptype, &pvalue, &ptraceback);
    PyErr_NormalizeException(&ptype, &pvalue, &ptraceback);
    PyObject *str = pvalue ? PyObject_Str(pvalue) : NULL;
    const char *cs = (str && PyUnicode_Check(str)) ? PyUnicode_AsUTF8(str) : NULL;
    cvlog(@"PYERR %@: %@", where, cs ? [NSString stringWithUTF8String:cs] : @"?");
    Py_XDECREF(str);
    Py_XDECREF(ptype);
    Py_XDECREF(pvalue);
    Py_XDECREF(ptraceback);
}

static NSString *cv_pyobj_to_nsstring(PyObject *obj) {
    if (!obj) return nil;
    PyObject *str = PyObject_Str(obj);
    if (!str) {
        cv_py_log_error(@"str()");
        return nil;
    }
    const char *cs = PyUnicode_Check(str) ? PyUnicode_AsUTF8(str) : NULL;
    NSString *out = cs ? [NSString stringWithUTF8String:cs] : nil;
    Py_DECREF(str);
    return out;
}

static BOOL cv_python_init(NSString *payloadDir) {
    PyConfig config;
    PyConfig_InitPythonConfig(&config);
    config.isolated = 1;
    config.use_environment = 0;
    config.user_site_directory = 0;
    config.write_bytecode = 0;

    NSString *home = [payloadDir stringByAppendingPathComponent:@"python"];
    PyStatus st = PyConfig_SetBytesString(&config, &config.home, home.UTF8String);
    if (PyStatus_Exception(st)) {
        cvlog(@"PYINIT home error: %s", st.err_msg ? st.err_msg : "?");
        PyConfig_Clear(&config);
        return NO;
    }
    st = PyConfig_SetBytesString(&config, &config.program_name, NSBundle.mainBundle.executablePath.UTF8String);
    if (PyStatus_Exception(st)) {
        cvlog(@"PYINIT program_name error: %s", st.err_msg ? st.err_msg : "?");
        PyConfig_Clear(&config);
        return NO;
    }
    st = Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    if (PyStatus_Exception(st)) {
        cvlog(@"PYINIT error: %s", st.err_msg ? st.err_msg : "?");
        return NO;
    }
    cvlog(@"PYINIT version=%s home=%@", Py_GetVersion(), home);

    PyObject *sysPath = PySys_GetObject("path");
    if (!sysPath) {
        cvlog(@"PYINIT no sys.path");
        return NO;
    }
    NSArray *extra = @[
        [payloadDir stringByAppendingPathComponent:@"site-packages"],
        [payloadDir stringByAppendingPathComponent:@"app"],
    ];
    for (NSInteger i = (NSInteger)extra.count - 1; i >= 0; i--) {
        PyObject *p = PyUnicode_DecodeFSDefault([extra[i] UTF8String]);
        if (!p) {
            cv_py_log_error(@"decode path");
            continue;
        }
        PyList_Insert(sysPath, 0, p);
        Py_DECREF(p);
    }
    if (PyErr_Occurred()) {
        cv_py_log_error(@"sys.path");
        PyErr_Clear();
    }
    /* Release the GIL on the main thread; worker queue acquires it via PyGILState_Ensure. */
    PyEval_SaveThread();
    return YES;
}

/* All functions below must be called with the GIL held. */
static BOOL cv_python_import_camdet(void) {
    if (g_load_fn && g_detect_fn) return YES;
    PyObject *mod = PyImport_ImportModule("camdet");
    if (!mod) {
        cv_py_log_error(@"import camdet");
        return NO;
    }
    PyObject *loadFn = PyObject_GetAttrString(mod, "load_model_json");
    PyObject *detectFn = PyObject_GetAttrString(mod, "detect_json");
    Py_DECREF(mod);
    if (!loadFn || !detectFn) {
        cv_py_log_error(@"get camdet functions");
        Py_XDECREF(loadFn);
        Py_XDECREF(detectFn);
        return NO;
    }
    g_load_fn = loadFn;
    g_detect_fn = detectFn;
    return YES;
}

static NSString *cv_python_load_model(NSString *path) {
    if (!g_load_fn) return @"{\"ok\":false,\"error\":\"python not ready\"}";
    PyObject *res = PyObject_CallFunction(g_load_fn, "s", path.UTF8String);
    if (!res) {
        cv_py_log_error(@"load_model_json");
        return @"{\"ok\":false,\"error\":\"python load_model_json failed\"}";
    }
    NSString *out = cv_pyobj_to_nsstring(res);
    Py_DECREF(res);
    return out ?: @"{\"ok\":false,\"error\":\"empty load result\"}";
}

static NSString *cv_python_detect(const void *bytes, NSUInteger len, int w, int h, int rotateCW, double conf, double nms, NSString *snapshotPath) {
    if (!g_detect_fn) return @"{\"ok\":false,\"error\":\"python not ready\"}";
    PyObject *pyBytes = PyBytes_FromStringAndSize((const char *)bytes, (Py_ssize_t)len);
    if (!pyBytes) {
        cv_py_log_error(@"PyBytes_FromStringAndSize");
        return @"{\"ok\":false,\"error\":\"bytes allocation failed\"}";
    }
    PyObject *res = PyObject_CallFunction(g_detect_fn, "Oiiidds", pyBytes, w, h, rotateCW, conf, nms,
                                          snapshotPath ? snapshotPath.UTF8String : "");
    Py_DECREF(pyBytes);
    if (!res) {
        cv_py_log_error(@"detect_json");
        return @"{\"ok\":false,\"error\":\"python detect_json failed\"}";
    }
    NSString *out = cv_pyobj_to_nsstring(res);
    Py_DECREF(res);
    return out ?: @"{\"ok\":false,\"error\":\"empty detect result\"}";
}

#pragma mark - Detection overlay view

@interface DetectOverlayView : UIView
@property (nonatomic, copy) NSArray *detections;
@property (nonatomic, assign) CGFloat frameW;
@property (nonatomic, assign) CGFloat frameH;
@end

@implementation DetectOverlayView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.userInteractionEnabled = NO;
        self.contentMode = UIViewContentModeRedraw;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    }
    return self;
}

- (void)updateFrameWidth:(CGFloat)w height:(CGFloat)h detections:(NSArray *)dets {
    self.frameW = w;
    self.frameH = h;
    self.detections = dets ?: @[];
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    if (self.detections.count == 0 || self.frameW <= 0 || self.frameH <= 0) return;
    CGSize boundsSize = self.bounds.size;
    if (boundsSize.width <= 0 || boundsSize.height <= 0) return;

    /* Preview layer uses AVLayerVideoGravityResizeAspectFill, portrait. */
    CGFloat scale = MAX(boundsSize.width / self.frameW, boundsSize.height / self.frameH);
    CGFloat dispW = self.frameW * scale;
    CGFloat dispH = self.frameH * scale;
    CGFloat offX = (boundsSize.width - dispW) * 0.5;
    CGFloat offY = (boundsSize.height - dispH) * 0.5;

    UIFont *font = [UIFont boldSystemFontOfSize:11.0];
    NSDictionary *textAttrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: [UIColor blackColor],
    };
    UIColor *green = [UIColor colorWithRed:0.0 green:1.0 blue:0.0 alpha:0.95];
    UIColor *greenBg = [UIColor colorWithRed:0.0 green:1.0 blue:0.0 alpha:0.82];

    for (NSDictionary *det in self.detections) {
        if (![det isKindOfClass:[NSDictionary class]]) continue;
        CGFloat x = [det[@"x"] doubleValue];
        CGFloat y = [det[@"y"] doubleValue];
        CGFloat w = [det[@"w"] doubleValue];
        CGFloat h = [det[@"h"] doubleValue];
        CGRect r = CGRectMake(offX + x * scale, offY + y * scale, w * scale, h * scale);
        r = CGRectIntersection(r, self.bounds);
        if (CGRectIsNull(r) || r.size.width < 1.0 || r.size.height < 1.0) continue;

        [green setStroke];
        UIBezierPath *path = [UIBezierPath bezierPathWithRect:r];
        path.lineWidth = 2.0;
        [path stroke];

        NSString *label = [NSString stringWithFormat:@"%@ %.2f", det[@"label"] ?: @"?", [det[@"score"] doubleValue]];
        CGSize ts = [label sizeWithAttributes:textAttrs];
        CGFloat lx = r.origin.x;
        if (lx + ts.width + 6.0 > boundsSize.width) lx = MAX(0.0, boundsSize.width - ts.width - 6.0);
        CGFloat ly = r.origin.y - ts.height - 4.0;
        if (ly < 0.0) ly = r.origin.y + 1.0;
        CGRect bg = CGRectMake(lx, ly, ts.width + 6.0, ts.height + 3.0);
        [greenBg setFill];
        [[UIBezierPath bezierPathWithRect:bg] fill];
        [label drawAtPoint:CGPointMake(lx + 3.0, ly + 1.0) withAttributes:textAttrs];
    }
}

@end

#pragma mark - Camera / detection controller

@interface CamVC : UIViewController <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, strong) AVCaptureSession *session;
@property (nonatomic, strong) AVCaptureVideoPreviewLayer *preview;
@property (nonatomic, strong) AVCaptureVideoDataOutput *videoOutput;

@property (nonatomic, strong) DetectOverlayView *overlay;
@property (nonatomic, strong) UIView *hudBg;
@property (nonatomic, strong) UILabel *hudLabel;
@property (nonatomic, strong) UIButton *modelButton;
@property (nonatomic, strong) UIView *panel;
@property (nonatomic, strong) UIScrollView *modelScroll;
@property (nonatomic, strong) UILabel *panelStatus;
@property (nonatomic, strong) UILabel *confLabel;
@property (nonatomic, strong) UILabel *nmsLabel;
@property (nonatomic, strong) UISlider *confSlider;
@property (nonatomic, strong) UISlider *nmsSlider;

@property (nonatomic, copy) NSArray<NSString *> *modelFiles;
@property (nonatomic, copy) NSString *selectedModelName;
@property (nonatomic, strong) NSDictionary *modelInfo;
@property (nonatomic, copy) NSString *lastError;

@property (nonatomic, assign) BOOL pythonReady;
@property (nonatomic, assign) BOOL modelLoaded;
@property (nonatomic, assign) BOOL switchingModel;
@property (nonatomic, assign) BOOL workerBusy;
@property (nonatomic, assign) CVPixelBufferRef latestPixelBuffer;
@property (nonatomic, assign) BOOL hasNewFrame;
@property (nonatomic, strong) NSMutableData *nv12Data;
@property (nonatomic, assign) BOOL loggedFirstFrame;
@property (nonatomic, assign) NSInteger modelLoadGeneration;
@property (nonatomic, assign) BOOL needResumeAfterBackground;

@property (nonatomic, assign) int frameCount;
@property (nonatomic, assign) CFAbsoluteTime lastFrameLogTime;

@property (nonatomic, assign) double conf;
@property (nonatomic, assign) double nms;
@property (nonatomic, assign) CGFloat frameW;
@property (nonatomic, assign) CGFloat frameH;
@property (nonatomic, copy) NSArray *detections;
@property (nonatomic, assign) int detectionCount;
@property (nonatomic, assign) double detFPS;
@property (nonatomic, assign) CFAbsoluteTime lastDetComplete;
@property (nonatomic, assign) double lastTotalMs;
@property (nonatomic, assign) double lastInferMs;
@property (nonatomic, assign) double lastPreMs;
@property (nonatomic, assign) double lastPostMs;
@property (nonatomic, assign) int lastCount;
@property (nonatomic, assign) CFAbsoluteTime lastErrorLogTime;

@property (nonatomic, strong) dispatch_queue_t frameQueue;
@property (nonatomic, strong) dispatch_queue_t workerQueue;
@end

@implementation CamVC

- (void)dealloc {
    if (_latestPixelBuffer) {
        CVPixelBufferRelease(_latestPixelBuffer);
        _latestPixelBuffer = NULL;
    }
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.view.userInteractionEnabled = YES;

    self.frameQueue = dispatch_queue_create("com.research.camview.frames", DISPATCH_QUEUE_SERIAL);
    self.workerQueue = dispatch_queue_create("com.research.camview.worker", DISPATCH_QUEUE_SERIAL);

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    double savedConf = [ud doubleForKey:@"cv_conf"];
    double savedNms = [ud doubleForKey:@"cv_nms"];
    self.conf = (savedConf > 0.0) ? savedConf : 0.25;
    self.nms = (savedNms > 0.0) ? savedNms : 0.45;
    self.selectedModelName = [ud stringForKey:@"cv_selected_model"];
    self.pythonReady = g_py_ready;
    self.detections = @[];
    self.lastError = @"";
    self.modelFiles = @[];

    [self configureCamera];
    [self setupUI];
    [self startBackgroundInit];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(appWillResignActive:) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(appDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    self.preview.frame = b;
    self.overlay.frame = b;
    self.hudBg.frame = CGRectMake(8, 8, b.size.width - 76, 56);
    self.hudLabel.frame = CGRectInset(self.hudBg.bounds, 4, 3);
    self.modelButton.frame = CGRectMake(b.size.width - 60, 8, 52, 32);
    self.panel.frame = b;
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskPortrait; }

#pragma mark Camera

- (AVCaptureDevice *)backCamera {
    AVCaptureDeviceDiscoverySession *ds = [AVCaptureDeviceDiscoverySession
        discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeBuiltInWideAngleCamera]
        mediaType:AVMediaTypeVideo
        position:AVCaptureDevicePositionBack];
    if (ds.devices.count > 0) return ds.devices.firstObject;
    return [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
}

- (void)configureCamera {
    cvlog(@"CAM auth=%ld setup begin", (long)[AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]);
    AVCaptureDevice *dev = [self backCamera];
    if (!dev) {
        cvlog(@"CAM ERROR no back camera");
        return;
    }
    cvlog(@"CAM device=%@ uniqueID=%@", dev.localizedName, dev.uniqueID);

    AVCaptureSession *session = [[AVCaptureSession alloc] init];
    self.session = session;
    if ([session canSetSessionPreset:AVCaptureSessionPreset1280x720]) {
        session.sessionPreset = AVCaptureSessionPreset1280x720;
        cvlog(@"CAM sessionPreset=AVCaptureSessionPreset1280x720");
    } else {
        cvlog(@"CAM ERROR preset 1280x720 not supported");
    }

    NSError *err = nil;
    if ([dev lockForConfiguration:&err]) {
        AVCaptureDeviceFormat *best = nil;
        double bestMax = 1e9, bestMin = 0;
        for (AVCaptureDeviceFormat *fmt in dev.formats) {
            CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription);
            if (d.width != 1280 || d.height != 720) continue;
            for (AVFrameRateRange *r in fmt.videoSupportedFrameRateRanges) {
                if (r.minFrameRate <= 30.0 && r.maxFrameRate >= 30.0 && r.maxFrameRate < bestMax) {
                    best = fmt;
                    bestMax = r.maxFrameRate;
                    bestMin = r.minFrameRate;
                }
            }
        }
        if (best) {
            dev.activeFormat = best;
            dev.activeVideoMinFrameDuration = CMTimeMake(1, 30);
            dev.activeVideoMaxFrameDuration = CMTimeMake(1, 30);
            CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(dev.activeFormat.formatDescription);
            cvlog(@"CAM activeFormat=%dx%d range=%.0f-%.0f min=%.4f max=%.4f", d.width, d.height, bestMin, bestMax,
                  CMTimeGetSeconds(dev.activeVideoMinFrameDuration), CMTimeGetSeconds(dev.activeVideoMaxFrameDuration));
        } else {
            cvlog(@"CAM ERROR no 1280x720@30 format");
        }
        [dev unlockForConfiguration];
    } else {
        cvlog(@"CAM ERROR lockForConfiguration: %@", err);
    }

    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:dev error:&err];
    if (!input) {
        cvlog(@"CAM ERROR deviceInput: %@", err);
        return;
    }
    if ([session canAddInput:input]) [session addInput:input];
    else {
        cvlog(@"CAM ERROR cannot add input");
        return;
    }

    AVCaptureVideoDataOutput *vout = [[AVCaptureVideoDataOutput alloc] init];
    vout.alwaysDiscardsLateVideoFrames = YES;
    vout.videoSettings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)};
    [vout setSampleBufferDelegate:self queue:self.frameQueue];
    if ([session canAddOutput:vout]) [session addOutput:vout];
    else cvlog(@"CAM ERROR cannot add videoDataOutput");
    self.videoOutput = vout;
    AVCaptureConnection *vconn = [vout connectionWithMediaType:AVMediaTypeVideo];
    cvlog(@"CAM dataOutput orientSupported=%d gravity=ResizeAspectFill",
          (int)vconn.isVideoOrientationSupported);

    AVCaptureVideoPreviewLayer *preview = [AVCaptureVideoPreviewLayer layerWithSession:session];
    preview.videoGravity = AVLayerVideoGravityResizeAspectFill;
    preview.frame = self.view.bounds;
    [self.view.layer addSublayer:preview];
    self.preview = preview;
    if (preview.connection.isVideoOrientationSupported) {
        preview.connection.videoOrientation = AVCaptureVideoOrientationPortrait;
    }

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:AVCaptureSessionDidStartRunningNotification object:session queue:nil usingBlock:^(NSNotification *n) {
        cvlog(@"CAM NOTIF didStartRunning");
    }];
    [nc addObserverForName:AVCaptureSessionDidStopRunningNotification object:session queue:nil usingBlock:^(NSNotification *n) {
        cvlog(@"CAM NOTIF didStopRunning");
    }];
    [nc addObserverForName:AVCaptureSessionRuntimeErrorNotification object:session queue:nil usingBlock:^(NSNotification *n) {
        cvlog(@"CAM NOTIF runtimeError %@", n.userInfo);
    }];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        cvlog(@"CAM startRunning...");
        [session startRunning];
        cvlog(@"CAM startRunning returned running=%d inputs=%lu outputs=%lu", (int)session.isRunning,
              (unsigned long)session.inputs.count, (unsigned long)session.outputs.count);
    });
}

#pragma mark UI

- (void)setupUI {
    self.overlay = [[DetectOverlayView alloc] initWithFrame:self.view.bounds];
    [self.view addSubview:self.overlay];

    self.hudBg = [[UIView alloc] initWithFrame:CGRectMake(8, 8, self.view.bounds.size.width - 76, 56)];
    self.hudBg.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.48];
    self.hudBg.layer.cornerRadius = 4.0;
    self.hudBg.userInteractionEnabled = NO;
    self.hudBg.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:self.hudBg];

    self.hudLabel = [[UILabel alloc] initWithFrame:CGRectInset(self.hudBg.bounds, 4, 3)];
    self.hudLabel.numberOfLines = 0;
    self.hudLabel.font = [UIFont systemFontOfSize:10.0];
    self.hudLabel.textColor = [UIColor whiteColor];
    self.hudLabel.backgroundColor = [UIColor clearColor];
    self.hudLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.hudBg addSubview:self.hudLabel];

    self.modelButton = [UIButton buttonWithType:UIButtonTypeCustom];
    self.modelButton.frame = CGRectMake(self.view.bounds.size.width - 60, 8, 52, 32);
    self.modelButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.25];
    self.modelButton.layer.cornerRadius = 4.0;
    [self.modelButton setTitle:@"模型" forState:UIControlStateNormal];
    [self.modelButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.modelButton.titleLabel.font = [UIFont systemFontOfSize:13.0];
    [self.modelButton addTarget:self action:@selector(showPanel) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.modelButton];

    [self setupPanel];
    [self refreshHUD];
}

- (void)stylePanelButton:(UIButton *)btn title:(NSString *)title {
    btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    btn.layer.cornerRadius = 6.0;
    [btn setTitle:title forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:13.0];
}

- (void)setupPanel {
    CGRect b = self.view.bounds;
    CGFloat w = b.size.width;

    self.panel = [[UIView alloc] initWithFrame:b];
    self.panel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.82];
    self.panel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.panel.hidden = YES;
    [self.view addSubview:self.panel];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, 28, w - 40, 26)];
    title.text = @"选择模型";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:17.0];
    [self.panel addSubview:title];

    UILabel *path = [[UILabel alloc] initWithFrame:CGRectMake(20, 56, w - 40, 16)];
    path.text = @"扫描 Documents/models，SSH 可放入 .onnx";
    path.textColor = [UIColor colorWithWhite:0.75 alpha:1.0];
    path.font = [UIFont systemFontOfSize:9.5];
    path.adjustsFontSizeToFitWidth = YES;
    path.minimumScaleFactor = 0.8;
    [self.panel addSubview:path];

    self.modelScroll = [[UIScrollView alloc] initWithFrame:CGRectMake(20, 78, w - 40, 140)];
    self.modelScroll.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    self.modelScroll.layer.cornerRadius = 6.0;
    self.modelScroll.alwaysBounceVertical = YES;
    [self.panel addSubview:self.modelScroll];

    UIButton *refresh = [UIButton buttonWithType:UIButtonTypeCustom];
    refresh.frame = CGRectMake(20, 226, 88, 32);
    [self stylePanelButton:refresh title:@"刷新目录"];
    [refresh addTarget:self action:@selector(refreshTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.panel addSubview:refresh];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeCustom];
    close.frame = CGRectMake(w - 20 - 88, 226, 88, 32);
    [self stylePanelButton:close title:@"关闭"];
    [close addTarget:self action:@selector(closePanel) forControlEvents:UIControlEventTouchUpInside];
    [self.panel addSubview:close];

    self.confLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, 272, w - 40, 18)];
    self.confLabel.textColor = [UIColor whiteColor];
    self.confLabel.font = [UIFont systemFontOfSize:12.0];
    [self.panel addSubview:self.confLabel];

    self.confSlider = [[UISlider alloc] initWithFrame:CGRectMake(20, 292, w - 40, 26)];
    self.confSlider.minimumValue = 0.05f;
    self.confSlider.maximumValue = 0.95f;
    self.confSlider.continuous = YES;
    self.confSlider.value = (float)self.conf;
    [self.confSlider addTarget:self action:@selector(confChanged:) forControlEvents:UIControlEventValueChanged];
    [self.panel addSubview:self.confSlider];

    self.nmsLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, 326, w - 40, 18)];
    self.nmsLabel.textColor = [UIColor whiteColor];
    self.nmsLabel.font = [UIFont systemFontOfSize:12.0];
    [self.panel addSubview:self.nmsLabel];

    self.nmsSlider = [[UISlider alloc] initWithFrame:CGRectMake(20, 346, w - 40, 26)];
    self.nmsSlider.minimumValue = 0.05f;
    self.nmsSlider.maximumValue = 0.95f;
    self.nmsSlider.continuous = YES;
    self.nmsSlider.value = (float)self.nms;
    [self.nmsSlider addTarget:self action:@selector(nmsChanged:) forControlEvents:UIControlEventValueChanged];
    [self.panel addSubview:self.nmsSlider];

    self.panelStatus = [[UILabel alloc] initWithFrame:CGRectMake(20, 384, w - 40, 140)];
    self.panelStatus.textColor = [UIColor colorWithWhite:0.82 alpha:1.0];
    self.panelStatus.font = [UIFont systemFontOfSize:10.0];
    self.panelStatus.numberOfLines = 0;
    [self.panel addSubview:self.panelStatus];

    [self refreshPanelLabels];
}

- (void)refreshPanelLabels {
    self.confLabel.text = [NSString stringWithFormat:@"置信度阈值: %.2f", self.conf];
    self.nmsLabel.text = [NSString stringWithFormat:@"NMS 阈值: %.2f", self.nms];
    self.confSlider.value = (float)self.conf;
    self.nmsSlider.value = (float)self.nms;
    if (self.modelLoaded && self.modelInfo) {
        id shapeObj = self.modelInfo[@"output_shape"];
        NSString *shapeStr = @"?";
        if ([shapeObj isKindOfClass:[NSArray class]]) {
            NSMutableArray *parts = [NSMutableArray array];
            for (id d in (NSArray *)shapeObj) [parts addObject:[NSString stringWithFormat:@"%@", d]];
            shapeStr = [parts componentsJoinedByString:@", "];
        } else if (shapeObj) {
            shapeStr = [NSString stringWithFormat:@"%@", shapeObj];
        }
        self.panelStatus.text = [NSString stringWithFormat:
            @"当前模型: %@\n输入: %@x%@ (%@)\n输出: [%@]  格式: %@\n类别: %@ (%@)\n加载 %@ ms, 预热 %@ ms",
            self.modelInfo[@"name"] ?: @"?",
            self.modelInfo[@"in_w"] ?: @"?",
            self.modelInfo[@"in_h"] ?: @"?",
            self.modelInfo[@"input_source"] ?: @"?",
            shapeStr,
            self.modelInfo[@"format"] ?: @"?",
            self.modelInfo[@"num_classes"] ?: @"?",
            self.modelInfo[@"class_source"] ?: @"?",
            self.modelInfo[@"load_ms"] ?: @"?",
            self.modelInfo[@"warmup_ms"] ?: @"?"];
    } else if (self.switchingModel) {
        self.panelStatus.text = [NSString stringWithFormat:@"正在加载: %@ ...", self.selectedModelName ?: @""];
    } else {
        self.panelStatus.text = self.lastError.length ? self.lastError : @"尚未加载模型";
    }
}

- (void)refreshHUD {
    if (!self.pythonReady) {
        self.hudLabel.text = @"Python 初始化失败\n仅相机预览\n查看 Documents/camview.log";
        return;
    }
    NSString *line1;
    if (self.switchingModel && self.selectedModelName.length) {
        line1 = [NSString stringWithFormat:@"模型: 加载中 %@", self.selectedModelName];
    } else if (self.modelLoaded) {
        line1 = [NSString stringWithFormat:@"模型: %@", self.selectedModelName ?: @"?"];
    } else {
        line1 = @"模型: 未加载（点右上角选择）";
    }
    NSString *line2;
    if (self.modelLoaded) {
        if (self.detectionCount > 0) {
            line2 = [NSString stringWithFormat:@"检测: %.1f fps | 推理: %.0f ms | 目标: %d", self.detFPS, self.lastInferMs, self.lastCount];
        } else {
            line2 = @"检测: 等待首帧...";
        }
    } else {
        line2 = self.lastError.length ? self.lastError : @"检测: 未启动";
    }
    NSString *line3;
    if (self.modelLoaded) {
        if (self.lastError.length) {
            line3 = [NSString stringWithFormat:@"错误: %@", self.lastError];
        } else {
            line3 = [NSString stringWithFormat:@"阈值 conf %.2f nms %.2f | 输入 %dx%d",
                     self.conf, self.nms, [self.modelInfo[@"in_w"] intValue], [self.modelInfo[@"in_h"] intValue]];
        }
    } else {
        line3 = [NSString stringWithFormat:@"conf %.2f nms %.2f | 模型数: %lu", self.conf, self.nms, (unsigned long)self.modelFiles.count];
    }
    self.hudLabel.text = [NSString stringWithFormat:@"%@\n%@\n%@", line1, line2, line3];
}

#pragma mark Model directory / selection

- (NSArray<NSString *> *)scanModelFiles {
    NSString *dir = cv_models_dir();
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSArray *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil] ?: @[];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *name in items) {
        if (![[name pathExtension].lowercaseString isEqualToString:@"onnx"]) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if ([[NSFileManager defaultManager] fileExistsAtPath:full isDirectory:&isDir] && !isDir) {
            [names addObject:name];
        }
    }
    [names sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    return names;
}

- (NSDictionary *)parseJSONString:(NSString *)json {
    if (!json.length) return @{};
    NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return @{};
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:[NSDictionary class]] ? obj : @{};
}

- (void)rebuildModelList {
    for (UIView *v in [self.modelScroll.subviews copy]) [v removeFromSuperview];
    self.modelFiles = [self scanModelFiles];
    CGFloat rowH = 34.0;
    CGFloat y = 0.0;
    if (self.modelFiles.count == 0) {
        UILabel *empty = [[UILabel alloc] initWithFrame:CGRectMake(8, 8, self.modelScroll.bounds.size.width - 16, 42)];
        empty.text = @"未找到 .onnx 模型\n请通过 SSH 放入 Documents/models";
        empty.textColor = [UIColor colorWithWhite:0.8 alpha:1.0];
        empty.font = [UIFont systemFontOfSize:11.0];
        empty.numberOfLines = 0;
        [self.modelScroll addSubview:empty];
        self.modelScroll.contentSize = CGSizeMake(self.modelScroll.bounds.size.width, 56);
        return;
    }
    for (NSUInteger i = 0; i < self.modelFiles.count; i++) {
        NSString *name = self.modelFiles[i];
        BOOL selected = [name isEqualToString:self.selectedModelName];
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.frame = CGRectMake(4, y + 4, self.modelScroll.bounds.size.width - 8, rowH);
        btn.backgroundColor = selected ? [UIColor colorWithRed:0.12 green:0.45 blue:0.22 alpha:0.9]
                                       : [UIColor colorWithWhite:1.0 alpha:0.10];
        btn.layer.cornerRadius = 5.0;
        [btn setTitle:[NSString stringWithFormat:@"%@%@", selected ? @"✓ " : @"", name] forState:UIControlStateNormal];
        [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont systemFontOfSize:13.0];
        btn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        btn.titleEdgeInsets = UIEdgeInsetsMake(0, 10, 0, 6);
        btn.tag = (NSInteger)i;
        [btn addTarget:self action:@selector(modelRowTapped:) forControlEvents:UIControlEventTouchUpInside];
        [self.modelScroll addSubview:btn];
        y += rowH + 4.0;
    }
    self.modelScroll.contentSize = CGSizeMake(self.modelScroll.bounds.size.width,
                                              MAX(y + 4.0, self.modelScroll.bounds.size.height));
}

- (void)showPanel {
    [self rebuildModelList];
    [self refreshPanelLabels];
    self.hudBg.hidden = YES;
    self.modelButton.hidden = YES;
    self.panel.hidden = NO;
    [self.view bringSubviewToFront:self.panel];
}

- (void)closePanel {
    self.panel.hidden = YES;
    self.hudBg.hidden = NO;
    self.modelButton.hidden = NO;
}

- (void)refreshTapped {
    [self rebuildModelList];
    [self refreshPanelLabels];
    cvlog(@"MODELS refreshed: %@", self.modelFiles);
}

- (void)modelRowTapped:(UIButton *)sender {
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= (NSInteger)self.modelFiles.count) return;
    NSString *name = self.modelFiles[idx];
    [self closePanel];
    [self loadModelNamed:name];
}

- (void)confChanged:(UISlider *)sender {
    self.conf = roundf(sender.value * 100.0f) / 100.0f;
    [[NSUserDefaults standardUserDefaults] setDouble:self.conf forKey:@"cv_conf"];
    [self refreshPanelLabels];
    [self refreshHUD];
}

- (void)nmsChanged:(UISlider *)sender {
    self.nms = roundf(sender.value * 100.0f) / 100.0f;
    [[NSUserDefaults standardUserDefaults] setDouble:self.nms forKey:@"cv_nms"];
    [self refreshPanelLabels];
    [self refreshHUD];
}

#pragma mark Background init / model loading / detection

- (void)startBackgroundInit {
    if (!self.pythonReady) {
        cvlog(@"PY not ready, preview only");
        [self refreshHUD];
        return;
    }
    NSString *modelsDir = cv_models_dir();
    [[NSFileManager defaultManager] createDirectoryAtPath:modelsDir withIntermediateDirectories:YES attributes:nil error:nil];

    dispatch_async(self.workerQueue, ^{
        PyGILState_STATE g = PyGILState_Ensure();
        BOOL imported = cv_python_import_camdet();
        PyGILState_Release(g);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!imported) {
                self.pythonReady = NO;
                self.lastError = @"camdet 导入失败";
                cvlog(@"PY ERROR import camdet failed");
                [self refreshHUD];
                return;
            }
            cvlog(@"PY camdet imported");
            [self scanModelsAndPickDefault];
        });
    });
}

- (void)scanModelsAndPickDefault {
    self.modelFiles = [self scanModelFiles];
    cvlog(@"MODELS dir=%@ files=%@", cv_models_dir(), self.modelFiles);
    if (self.modelFiles.count == 0) {
        self.modelLoaded = NO;
        self.lastError = @"models 目录没有 .onnx 模型";
        [self rebuildModelList];
        [self refreshHUD];
        return;
    }
    NSString *pick = nil;
    if (self.selectedModelName.length && [self.modelFiles containsObject:self.selectedModelName]) {
        pick = self.selectedModelName;
    } else {
        pick = self.modelFiles.firstObject;
    }
    [self rebuildModelList];
    [self loadModelNamed:pick];
}

- (void)loadModelNamed:(NSString *)name {
    if (!name.length) return;
    if (!self.pythonReady) {
        self.lastError = @"Python 未就绪";
        [self refreshHUD];
        return;
    }
    NSInteger gen = 0;
    @synchronized(self) {
        self.modelLoadGeneration++;
        gen = self.modelLoadGeneration;
        self.switchingModel = YES;
        if (self.latestPixelBuffer) {
            CVPixelBufferRelease(self.latestPixelBuffer);
            self.latestPixelBuffer = NULL;
        }
        self.hasNewFrame = NO;
    }
    self.selectedModelName = name;
    [[NSUserDefaults standardUserDefaults] setObject:name forKey:@"cv_selected_model"];
    self.modelLoaded = NO;
    self.modelInfo = nil;
    self.lastError = @"";
    self.detectionCount = 0;
    self.detFPS = 0.0;
    self.lastCount = 0;
    self.lastTotalMs = 0.0;
    self.lastDetComplete = 0.0;
    self.detections = @[];
    [self.overlay updateFrameWidth:0 height:0 detections:@[]];
    [self refreshPanelLabels];
    [self refreshHUD];

    cvlog(@"MODEL load begin: %@ (gen=%ld)", name, (long)gen);
    NSString *path = [cv_models_dir() stringByAppendingPathComponent:name];
    dispatch_async(self.workerQueue, ^{
        PyGILState_STATE g = PyGILState_Ensure();
        NSString *json = cv_python_load_model(path);
        PyGILState_Release(g);
        NSDictionary *info = [self parseJSONString:json];
        BOOL ok = [info[@"ok"] boolValue];
        BOOL current = NO;
        @synchronized(self) {
            if (self.modelLoadGeneration == gen) {
                self.switchingModel = NO;
                current = YES;
            }
        }
        if (!current) {
            cvlog(@"MODEL load superseded: %@", name);
            return;
        }
        if (!ok) {
            cvlog(@"MODEL load failed: %@ raw=%@", info[@"error"] ?: @"?",
                  json.length > 500 ? [json substringToIndex:500] : json);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.modelLoadGeneration != gen) return;
            if (ok) {
                self.modelInfo = info;
                self.modelLoaded = YES;
                self.lastError = @"";
                cvlog(@"MODEL loaded: name=%@ input=%dx%d src=%@ shape=%@ fmt=%@ classes=%@ cls_src=%@ load_ms=%@ warm_ms=%@",
                      info[@"name"], [info[@"in_w"] intValue], [info[@"in_h"] intValue], info[@"input_source"],
                      info[@"output_shape"], info[@"format"], info[@"num_classes"], info[@"class_source"],
                      info[@"load_ms"], info[@"warmup_ms"]);
            } else {
                self.modelInfo = nil;
                self.modelLoaded = NO;
                self.lastError = [NSString stringWithFormat:@"模型加载失败: %@", info[@"error"] ?: @"unknown"];
            }
            [self rebuildModelList];
            [self refreshPanelLabels];
            [self refreshHUD];
        });
    });
}

- (void)logDetectionErrorOnce:(NSString *)msg {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    @synchronized(self) {
        if (now - self.lastErrorLogTime < 10.0) return;
        self.lastErrorLogTime = now;
    }
    cvlog(@"DET ERROR %@", msg);
    NSString *shortMsg = msg.length > 120 ? [msg substringToIndex:120] : msg;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.lastError = shortMsg;
        [self refreshHUD];
    });
}

- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer fromConnection:(AVCaptureConnection *)connection {
    self.frameCount++;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (self.frameCount == 1) {
        self.lastFrameLogTime = now;
        CVImageBufferRef imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
        size_t pw = imageBuffer ? CVPixelBufferGetWidth(imageBuffer) : 0;
        size_t ph = imageBuffer ? CVPixelBufferGetHeight(imageBuffer) : 0;
        cvlog(@"FIRST FRAME buffer=%zux%zu orientSupported=%d", pw, ph, (int)connection.isVideoOrientationSupported);
    } else if (self.frameCount % 30 == 0) {
        double dt = now - self.lastFrameLogTime;
        self.lastFrameLogTime = now;
        cvlog(@"FRAMES total=%d last30fps=%.1f", self.frameCount, dt > 0 ? 30.0 / dt : 0.0);
    }

    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pb) return;

    BOOL ready = NO;
    @synchronized(self) {
        ready = self.pythonReady && self.modelLoaded && !self.switchingModel;
    }
    if (!ready) return;

    BOOL shouldStart = NO;
    @synchronized(self) {
        if (self.latestPixelBuffer) CVPixelBufferRelease(self.latestPixelBuffer);
        self.latestPixelBuffer = CVPixelBufferRetain(pb);
        self.hasNewFrame = YES;
        if (!self.workerBusy) {
            self.workerBusy = YES;
            shouldStart = YES;
        }
    }
    if (shouldStart) {
        dispatch_async(self.workerQueue, ^{
            [self detectionLoop];
        });
    }
}

- (void)detectionLoop {
    while (YES) {
        CVPixelBufferRef buf = NULL;
        BOOL stop = NO;
        @synchronized(self) {
            BOOL ready = self.pythonReady && self.modelLoaded && !self.switchingModel;
            if (!ready) {
                if (self.latestPixelBuffer) {
                    CVPixelBufferRelease(self.latestPixelBuffer);
                    self.latestPixelBuffer = NULL;
                }
                self.hasNewFrame = NO;
                self.workerBusy = NO;
                stop = YES;
            } else if (self.latestPixelBuffer) {
                buf = self.latestPixelBuffer;
                self.latestPixelBuffer = NULL;
                self.hasNewFrame = NO;
            } else {
                self.workerBusy = NO;
                stop = YES;
            }
        }
        if (stop) break;
        [self processPixelBuffer:buf];
        CVPixelBufferRelease(buf);
    }
}

- (void)processPixelBuffer:(CVPixelBufferRef)buf {
    size_t w = CVPixelBufferGetWidth(buf);
    size_t h = CVPixelBufferGetHeight(buf);
    OSType fmt = CVPixelBufferGetPixelFormatType(buf);
    size_t planes = CVPixelBufferGetPlaneCount(buf);
    if (!self.loggedFirstFrame) {
        self.loggedFirstFrame = YES;
        cvlog(@"PIXBUF dims=%zux%zu fmt=0x%08x planes=%zu", w, h, (unsigned)fmt, planes);
    }
    if (planes < 2 || (w % 2) || (h % 2) || w < 2 || h < 2) {
        [self logDetectionErrorOnce:[NSString stringWithFormat:@"unsupported pixel buffer fmt=0x%08x planes=%zu dims=%zux%zu",
                                    (unsigned)fmt, planes, w, h]];
        return;
    }

    NSUInteger ySize = (NSUInteger)(w * h);
    NSUInteger uvSize = ySize / 2;
    NSUInteger need = ySize + uvSize;

    CVPixelBufferLockBaseAddress(buf, kCVPixelBufferLock_ReadOnly);
    const uint8_t *yBase = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buf, 0);
    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0);
    const uint8_t *uvBase = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buf, 1);
    size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 1);
    if (!yBase || !uvBase) {
        CVPixelBufferUnlockBaseAddress(buf, kCVPixelBufferLock_ReadOnly);
        [self logDetectionErrorOnce:@"null plane base address"];
        return;
    }
    if (!self.nv12Data) self.nv12Data = [NSMutableData dataWithLength:need];
    else if (self.nv12Data.length != need) self.nv12Data.length = need;
    uint8_t *dst = (uint8_t *)self.nv12Data.mutableBytes;
    if (yStride == w) {
        memcpy(dst, yBase, ySize);
    } else {
        for (size_t r = 0; r < h; r++) memcpy(dst + r * w, yBase + r * yStride, w);
    }
    uint8_t *uvDst = dst + ySize;
    if (uvStride == w) {
        memcpy(uvDst, uvBase, uvSize);
    } else {
        for (size_t r = 0; r < h / 2; r++) memcpy(uvDst + r * w, uvBase + r * uvStride, w);
    }
    CVPixelBufferUnlockBaseAddress(buf, kCVPixelBufferLock_ReadOnly);

    int rotateCW = (w > h) ? 1 : 0;
    double conf = 0.0, nms = 0.0;
    @synchronized(self) {
        conf = self.conf;
        nms = self.nms;
    }

    NSString *snapshotPath = @"";
    NSString *reqPath = [cv_documents_dir() stringByAppendingPathComponent:@"request_snapshot"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:reqPath]) {
        [[NSFileManager defaultManager] removeItemAtPath:reqPath error:nil];
        snapshotPath = [cv_documents_dir() stringByAppendingPathComponent:@"snapshot.jpg"];
    }

    NSInteger genAtStart = 0;
    @synchronized(self) {
        genAtStart = self.modelLoadGeneration;
    }
    PyGILState_STATE g = PyGILState_Ensure();
    NSString *json = cv_python_detect(self.nv12Data.bytes, self.nv12Data.length, (int)w, (int)h, rotateCW, conf, nms, snapshotPath);
    PyGILState_Release(g);

    NSDictionary *dict = [self parseJSONString:json];
    if (![dict[@"ok"] boolValue]) {
        NSString *err = dict[@"error"] ?: @"invalid result";
        NSString *trace = dict[@"trace"] ?: @"";
        if (trace.length > 300) trace = [trace substringToIndex:300];
        [self logDetectionErrorOnce:[NSString stringWithFormat:@"%@ | %@", err, trace]];
        return;
    }
    if ([dict[@"snapshot"] boolValue]) cvlog(@"SNAPSHOT saved %@", snapshotPath);
    NSArray *dets = [dict[@"detections"] isKindOfClass:[NSArray class]] ? dict[@"detections"] : @[];
    int fw = [dict[@"fw"] intValue];
    int fh = [dict[@"fh"] intValue];
    double totalMs = [dict[@"total_ms"] doubleValue];
    double inferMs = [dict[@"infer_ms"] doubleValue];
    double preMs = [dict[@"pre_ms"] doubleValue];
    double postMs = [dict[@"post_ms"] doubleValue];

    dispatch_async(dispatch_get_main_queue(), ^{
        [self applyDetection:dets frameW:fw frameH:fh totalMs:totalMs inferMs:inferMs preMs:preMs postMs:postMs gen:genAtStart];
    });
}

- (void)applyDetection:(NSArray *)dets frameW:(int)fw frameH:(int)fh totalMs:(double)totalMs inferMs:(double)inferMs preMs:(double)preMs postMs:(double)postMs gen:(NSInteger)gen {
    if (gen != self.modelLoadGeneration || self.switchingModel) return;
    self.lastError = @"";
    self.frameW = fw;
    self.frameH = fh;
    self.detections = dets;
    [self.overlay updateFrameWidth:fw height:fh detections:dets];
    self.lastTotalMs = totalMs;
    self.lastInferMs = inferMs;
    self.lastPreMs = preMs;
    self.lastPostMs = postMs;
    self.lastCount = (int)dets.count;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (self.lastDetComplete > 0.0) {
        double dt = now - self.lastDetComplete;
        if (dt > 0.0) {
            double instant = 1.0 / dt;
            self.detFPS = (self.detFPS > 0.0) ? (0.7 * self.detFPS + 0.3 * instant) : instant;
        }
    }
    self.lastDetComplete = now;
    self.detectionCount++;
    if (self.detectionCount <= 2 || self.detectionCount % 5 == 0) {
        cvlog(@"DET #%d model=%@ count=%d det_fps=%.2f total=%.0fms infer=%.0fms pre=%.0fms post=%.0fms frame=%dx%d",
              self.detectionCount, self.selectedModelName ?: @"?", (int)dets.count, self.detFPS,
              totalMs, inferMs, preMs, postMs, fw, fh);
    }
    [self refreshHUD];
}

#pragma mark App lifecycle

- (void)appWillResignActive:(NSNotification *)note {
    if (!self.session.isRunning) return;
    self.needResumeAfterBackground = YES;
    @synchronized(self) {
        if (self.latestPixelBuffer) {
            CVPixelBufferRelease(self.latestPixelBuffer);
            self.latestPixelBuffer = NULL;
        }
        self.hasNewFrame = NO;
    }
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [self.session stopRunning];
        cvlog(@"CAM stopped (resign active)");
    });
}

- (void)appDidBecomeActive:(NSNotification *)note {
    if (!self.needResumeAfterBackground) return;
    self.needResumeAfterBackground = NO;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        if (!self.session.isRunning) {
            [self.session startRunning];
            cvlog(@"CAM restarted (become active) running=%d", (int)self.session.isRunning);
        }
    });
}

@end

#pragma mark - AppDelegate

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    cvlog_reset();
    cvlog(@"APP launch bundle=%@", NSBundle.mainBundle.bundlePath);

    NSString *payload = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Payload"];
    BOOL pyok = cv_python_init(payload);
    g_py_ready = pyok;
    cvlog(@"PYINIT ok=%d payload=%@", (int)pyok, payload);

    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [[CamVC alloc] init];
    self.window.backgroundColor = [UIColor blackColor];
    [self.window makeKeyAndVisible];
    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
