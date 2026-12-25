// Tweak.mm - Brawl Stars v70.877 (iOS arm64) native dylib: HUD + Auto-Aim + Auto-Dodge
// Build (macOS / GitHub Actions macos-latest):
//   clang++ -arch arm64 -isysroot $(xcrun --sdk iphoneos --show-sdk-path) -miphoneos-version-min=14.0 \
//     -shared -fobjc-arc -O2 -framework Foundation -framework UIKit -framework QuartzCore \
//     -install_name @rpath/Tale.framework/Tale.dylib -o TaleNew.dylib Tweak.mm

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <mach-o/dyld.h>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <unordered_map>
#include <unordered_set>

namespace cfg {
    constexpr float kAimMaxRange      = 3600.0f; // 12 tiles * 300 units
    constexpr float kDodgeDangerDist  = 1500.0f; // 5 tiles * 300 units
    constexpr float kDodgePerpRadius  = 360.0f;  // 1.2 tiles * 300 units
}

// Derived from Payload/laser.app/laser (v70.877, arm64)
namespace offsets {
    // Static singletons (RVAs)
    constexpr uintptr_t kGameModeGlobal   = 0x1274310; // GameMode*
    constexpr uintptr_t kInputRootGlobal  = 0x1273fe8; // InputMgrRoot*

    // GameMode -> LogicBattleModeClient -> LogicGameObjectManager
    constexpr uintptr_t kBattleMgrOff     = 0x48;
    constexpr uintptr_t kBattleModeOff    = 0x28;
    constexpr uintptr_t kGomOff           = 0x28;
    constexpr uintptr_t kOwnCharIdOff     = 0x100;     // int32 GlobalID

    // LogicGameObjectManager
    constexpr uintptr_t kCharVecPtr       = 0x28;      // Character**
    constexpr uintptr_t kCharVecCnt       = 0x34;      // int32
    constexpr uintptr_t kProjVecPtr       = 0x58;      // Projectile**
    constexpr uintptr_t kProjVecCnt       = 0x64;      // int32

    // LogicGameObjectClient / LogicCharacterClient
    constexpr uintptr_t kGlobalIdOff      = 0x08;      // int32
    constexpr uintptr_t kPosXOff          = 0x30;      // int32
    constexpr uintptr_t kPosYOff          = 0x34;      // int32
    constexpr uintptr_t kTeamOff          = 0x40;      // int32
    constexpr uintptr_t kHpOff            = 0xc4;      // int32

    // InputMgrRoot -> InputController
    constexpr uintptr_t kInputCtrlOff     = 0x9b0;
    constexpr uintptr_t kInputMoveX       = 0xa70;     // float
    constexpr uintptr_t kInputMoveY       = 0xa74;     // float
    constexpr uintptr_t kInputMoveDX      = 0xa80;     // float
    constexpr uintptr_t kInputMoveDY      = 0xa84;     // float
    constexpr uintptr_t kInputAtkX        = 0xaa0;     // float
    constexpr uintptr_t kInputAtkY        = 0xaa4;     // float
    constexpr uintptr_t kInputMoveActive  = 0x10a8;    // uint8
    constexpr uintptr_t kInputAtkActive   = 0x10a9;    // uint8
}

struct Vec2 {
    float x = 0.0f, y = 0.0f;
    float lenSq() const { return x * x + y * y; }
    float len() const { return std::sqrt(lenSq()); }
    Vec2 norm() const {
        float l = len();
        return (l > 1e-5f) ? Vec2{x / l, y / l} : Vec2{0.0f, 0.0f};
    }
};

struct ProjPos { int32_t x, y; };

static bool g_autoAim   = false;
static bool g_autoDodge = false;
static uintptr_t g_base = 0;
static std::unordered_map<int32_t, ProjPos> g_prevProj;

template <typename T>
static inline T read_mem(uintptr_t addr) {
    if (!addr) return T{};
    return *reinterpret_cast<const T*>(addr);
}

template <typename T>
static inline void write_mem(uintptr_t addr, T val) {
    if (!addr) return;
    *reinterpret_cast<T*>(addr) = val;
}

static uintptr_t resolve_laser_base() {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; ++i) {
        const char* name = _dyld_get_image_name(i);
        if (name && std::strstr(name, "/laser")) {
            return reinterpret_cast<uintptr_t>(_dyld_get_image_header(i));
        }
    }
    return 0;
}

static Vec2 compute_auto_aim(int32_t ownId, int32_t ownTeam, int32_t sx, int32_t sy, uintptr_t arr, int32_t cnt) {
    float bestD2 = cfg::kAimMaxRange * cfg::kAimMaxRange;
    float bx = 0.0f, by = 0.0f;
    bool found = false;

    for (int32_t i = 0; i < cnt; ++i) {
        uintptr_t c = read_mem<uintptr_t>(arr + i * 8);
        if (!c) continue;
        if (read_mem<int32_t>(c + offsets::kGlobalIdOff) == ownId) continue;
        if (read_mem<int32_t>(c + offsets::kTeamOff) == ownTeam) continue;
        if (read_mem<int32_t>(c + offsets::kHpOff) <= 0) continue;

        float dx = static_cast<float>(read_mem<int32_t>(c + offsets::kPosXOff) - sx);
        float dy = static_cast<float>(read_mem<int32_t>(c + offsets::kPosYOff) - sy);
        float d2 = dx * dx + dy * dy;
        if (d2 < bestD2) {
            bestD2 = d2;
            bx = dx; by = dy;
            found = true;
        }
    }
    return found ? Vec2{bx, by}.norm() : Vec2{0.0f, 0.0f};
}

static Vec2 compute_auto_dodge(int32_t ownTeam, int32_t sx, int32_t sy, uintptr_t arr, int32_t cnt) {
    float ex = 0.0f, ey = 0.0f;
    std::unordered_set<int32_t> active;

    for (int32_t i = 0; i < cnt; ++i) {
        uintptr_t p = read_mem<uintptr_t>(arr + i * 8);
        if (!p) continue;
        int32_t gid = read_mem<int32_t>(p + offsets::kGlobalIdOff);
        active.insert(gid);
        int32_t x = read_mem<int32_t>(p + offsets::kPosXOff);
        int32_t y = read_mem<int32_t>(p + offsets::kPosYOff);

        auto it = g_prevProj.find(gid);
        if (it == g_prevProj.end()) {
            g_prevProj[gid] = {x, y};
            continue;
        }
        int32_t vx = x - it->second.x;
        int32_t vy = y - it->second.y;
        it->second = {x, y};

        if (read_mem<int32_t>(p + offsets::kTeamOff) == ownTeam) continue;
        if (vx == 0 && vy == 0) continue;

        float tx = static_cast<float>(sx - x);
        float ty = static_cast<float>(sy - y);
        float dist = std::sqrt(tx * tx + ty * ty);
        if (dist > cfg::kDodgeDangerDist || dist < 1e-3f) continue;

        Vec2 vn = Vec2{static_cast<float>(vx), static_cast<float>(vy)}.norm();
        float along = tx * vn.x + ty * vn.y;
        if (along <= 0.0f) continue;

        float px = static_cast<float>(sx) - (static_cast<float>(x) + vn.x * along);
        float py = static_cast<float>(sy) - (static_cast<float>(y) + vn.y * along);
        float pDist = std::sqrt(px * px + py * py);
        if (pDist < cfg::kDodgePerpRadius) {
            Vec2 side = (pDist > 1e-3f) ? Vec2{px, py}.norm() : Vec2{-vn.y, vn.x};
            float w = (cfg::kDodgeDangerDist - dist) / cfg::kDodgeDangerDist;
            ex += side.x * w;
            ey += side.y * w;
        }
    }

    for (auto it = g_prevProj.begin(); it != g_prevProj.end(); ) {
        if (active.find(it->first) == active.end()) it = g_prevProj.erase(it);
        else ++it;
    }

    return Vec2{ex, ey}.norm();
}

static void tick_logic() {
    if (!g_base || (!g_autoAim && !g_autoDodge)) return;

    uintptr_t gameMode = read_mem<uintptr_t>(g_base + offsets::kGameModeGlobal);
    if (!gameMode) return;
    uintptr_t battleMgr = read_mem<uintptr_t>(gameMode + offsets::kBattleMgrOff);
    if (!battleMgr) return;
    uintptr_t battle = read_mem<uintptr_t>(battleMgr + offsets::kBattleModeOff);
    if (!battle) return;
    uintptr_t gom = read_mem<uintptr_t>(battle + offsets::kGomOff);
    if (!gom) return;

    uintptr_t inputRoot = read_mem<uintptr_t>(g_base + offsets::kInputRootGlobal);
    if (!inputRoot) return;
    uintptr_t inputCtrl = read_mem<uintptr_t>(inputRoot + offsets::kInputCtrlOff);
    if (!inputCtrl) return;

    int32_t ownId = read_mem<int32_t>(battle + offsets::kOwnCharIdOff);
    uintptr_t charArr = read_mem<uintptr_t>(gom + offsets::kCharVecPtr);
    int32_t charCnt = read_mem<int32_t>(gom + offsets::kCharVecCnt);
    if (!charArr || charCnt <= 0 || charCnt > 512) return;

    int32_t sx = 0, sy = 0, ownTeam = -1;
    bool foundSelf = false;
    for (int32_t i = 0; i < charCnt; ++i) {
        uintptr_t c = read_mem<uintptr_t>(charArr + i * 8);
        if (c && read_mem<int32_t>(c + offsets::kGlobalIdOff) == ownId) {
            sx = read_mem<int32_t>(c + offsets::kPosXOff);
            sy = read_mem<int32_t>(c + offsets::kPosYOff);
            ownTeam = read_mem<int32_t>(c + offsets::kTeamOff);
            foundSelf = true;
            break;
        }
    }
    if (!foundSelf) return;

    if (g_autoAim && read_mem<uint8_t>(inputCtrl + offsets::kInputAtkActive) != 0) {
        Vec2 aim = compute_auto_aim(ownId, ownTeam, sx, sy, charArr, charCnt);
        if (aim.lenSq() > 0.0f) {
            write_mem<float>(inputCtrl + offsets::kInputAtkX, aim.x);
            write_mem<float>(inputCtrl + offsets::kInputAtkY, aim.y);
        }
    }

    if (g_autoDodge) {
        uintptr_t projArr = read_mem<uintptr_t>(gom + offsets::kProjVecPtr);
        int32_t projCnt = read_mem<int32_t>(gom + offsets::kProjVecCnt);
        if (projArr && projCnt > 0 && projCnt <= 512) {
            Vec2 mv = compute_auto_dodge(ownTeam, sx, sy, projArr, projCnt);
            if (mv.lenSq() > 0.0f) {
                write_mem<uint8_t>(inputCtrl + offsets::kInputMoveActive, 1);
                write_mem<float>(inputCtrl + offsets::kInputMoveX, mv.x);
                write_mem<float>(inputCtrl + offsets::kInputMoveY, mv.y);
                write_mem<float>(inputCtrl + offsets::kInputMoveDX, mv.x);
                write_mem<float>(inputCtrl + offsets::kInputMoveDY, mv.y);
            }
        }
    }
}

@interface TaleHudController : NSObject
@property (nonatomic, strong) UIView* panel;
@property (nonatomic, strong) UIButton* aimBtn;
@property (nonatomic, strong) UIButton* dodgeBtn;
@property (nonatomic, strong) CADisplayLink* link;
@end

@implementation TaleHudController
- (void)install {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIWindow* win = nil;
        for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow* w in ((UIWindowScene*)scene).windows) {
                    if (w.isKeyWindow) { win = w; break; }
                }
                if (!win && ((UIWindowScene*)scene).windows.count > 0) {
                    win = ((UIWindowScene*)scene).windows.firstObject;
                }
            }
            if (win) break;
        }
        if (!win) return;

        self.panel = [[UIView alloc] initWithFrame:CGRectMake(20, 60, 170, 96)];
        self.panel.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.85];
        self.panel.layer.cornerRadius = 10.0;
        self.panel.layer.borderWidth = 1.0;
        self.panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.2].CGColor;

        UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
        [self.panel addGestureRecognizer:pan];

        self.aimBtn = [self makeButtonWithTitle:@"Auto-Aim: OFF" y:10 action:@selector(toggleAim)];
        self.dodgeBtn = [self makeButtonWithTitle:@"Auto-Dodge: OFF" y:52 action:@selector(toggleDodge)];
        [self.panel addSubview:self.aimBtn];
        [self.panel addSubview:self.dodgeBtn];
        [win addSubview:self.panel];

        self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(onFrame)];
        [self.link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    });
}

- (UIButton*)makeButtonWithTitle:(NSString*)title y:(CGFloat)y action:(SEL)sel {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = CGRectMake(10, y, 150, 34);
    b.backgroundColor = [UIColor colorWithWhite:0.18 alpha:1.0];
    b.layer.cornerRadius = 6.0;
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)toggleAim {
    g_autoAim = !g_autoAim;
    [self.aimBtn setTitle:(g_autoAim ? @"Auto-Aim: ON" : @"Auto-Aim: OFF") forState:UIControlStateNormal];
    self.aimBtn.backgroundColor = g_autoAim ? [UIColor systemGreenColor] : [UIColor colorWithWhite:0.18 alpha:1.0];
}

- (void)toggleDodge {
    g_autoDodge = !g_autoDodge;
    [self.dodgeBtn setTitle:(g_autoDodge ? @"Auto-Dodge: ON" : @"Auto-Dodge: OFF") forState:UIControlStateNormal];
    self.dodgeBtn.backgroundColor = g_autoDodge ? [UIColor systemGreenColor] : [UIColor colorWithWhite:0.18 alpha:1.0];
}

- (void)onPan:(UIPanGestureRecognizer*)gr {
    CGPoint d = [gr translationInView:self.panel.superview];
    self.panel.center = CGPointMake(self.panel.center.x + d.x, self.panel.center.y + d.y);
    [gr setTranslation:CGPointZero inView:self.panel.superview];
}

- (void)onFrame {
    tick_logic();
}
@end

static TaleHudController* g_hud = nil;

__attribute__((constructor))
static void tale_init() {
    g_base = resolve_laser_base();
    g_hud = [[TaleHudController alloc] init];
    [g_hud install];
}
