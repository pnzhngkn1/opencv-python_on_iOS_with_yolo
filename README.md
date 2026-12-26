# CamView YOLO v1.0

面向已越狱 iPhone 的自包含相机目标检测 App（当前验证设备：iPhone 5s / iOS 12.5.8 / arm64）。
全屏后置摄像头 720p30 实时预览 + 内嵌 CPython/OpenCV 推理的 YOLO ONNX 通用 COCO 目标检测 + App 内模型选择与阈值调节。

## 1. 目录结构

```
CamView-YOLO/
├── README.md
├── install.sh                         # 一键安装App + 模型（设备上 root 执行）
├── packages/
│   ├── com.research.camview_1.0_iphoneos-arm.deb   # 推荐安装包（dpkg / Filza）
│   └── CamView-YOLO-1.0.ipa                        # ad-hoc 签名 IPA（Filza/AppSync）
├── models/				# 你需要手动把模型放进此目录，然后跑一次install.sh方可导入
│   ├── yolo26n.onnx                   # 默认模型（较快）
│   └── yolov8n.onnx                   # 备选模型
├── source/
│   ├── main.m                         # 完整 ObjC 源码（相机 + 内嵌 Python + 检测叠加层 + 模型面板）
│   ├── Info.plist                     # App 元数据
│   ├── entitlements.plist             # 签名权限（相机、skip-library-validation 等）
│   ├── build.sh                       # 在越狱设备上重新编译并 ldid 签名
│   └── Payload/app/
│       ├── camdet.py                  # Python 检测后端（ONNX 解析/预处理/后处理/NMS/计时）
│       └── coco.names                 # COCO 80 类名称
└── screenshots/
    ├── snapshot-scene1.jpg            # 真实相机画面 + 检测框合成快照
    ├── snapshot-scene2.jpg            # 真实相机画面 + 检测框合成快照
    ├── main-hud.png                   # App 主界面截图（HUD + 叠加框）
    └── panel.png                      # 模型选择/阈值面板截图
```

> 说明：App 本体（deb/IPA）不包含模型文件；`install.sh` 会把 `models/*.onnx` 复制到 App 沙盒的
> `Documents/models/` 并维护软链 `/var/mobile/CamViewModels`。模型运行时文件位于
> `/Applications/CamView.app/Payload/`（精简 Python 标准库 + NumPy + OpenCV）。

## 2. 快速安装（SSH root）

```sh
cd /var/mobile/Downloads/CamView-YOLO
sh install.sh
```

首次安装如果提示未找到数据容器（App 尚未启动过），先启动一次 CamView，再执行一次 `install.sh`：

```sh
uiopen com.research.camview
sleep 2
sh install.sh
```

`install.sh` 会完成：

1. `dpkg -i packages/com.research.camview_1.0_iphoneos-arm.deb` 安装/覆盖 `/Applications/CamView.app`；
2. 自动查找当前 CamView 数据容器（优先用 `/var/mobile/CamViewModels` 软链，其次按容器元数据 + `camview.log` 定位）；
3. 把 `models/*.onnx` 复制到 `<容器>/Documents/models/` 并更新软链 `/var/mobile/CamViewModels`。

手动安装方式：

```sh
dpkg -i /var/mobile/Downloads/CamView-YOLO/packages/com.research.camview_1.0_iphoneos-arm.deb
# 启动一次 App 创建数据容器后，复制模型：
DOC=$(find /var/mobile/Containers/Data/Application -maxdepth 2 -name camview.log 2>/dev/null | head -1 | xargs dirname)
mkdir -p "$DOC/models"
cp /var/mobile/Downloads/CamView-YOLO/models/*.onnx "$DOC/models/"
chown -R mobile:mobile "$DOC/models"
ln -sfn "$DOC/models" /var/mobile/CamViewModels
```

IPA 安装：`packages/CamView-YOLO-1.0.ipa` 为非 Apple 签名的 ad-hoc 包，仅适用于越狱环境，
可用 Filza / AppSync 安装；推荐优先使用 deb 或 `install.sh`。

## 3. 模型管理与导入

- App 扫描沙盒 `Documents/models/` 下所有 `*.onnx`（扩展名大小写不敏感）。
- `/var/mobile/CamViewModels` 是指向该目录的稳定软链，方便通过 SSH 导入模型：

  ```sh
  cp your_model.onnx /var/mobile/CamViewModels/
  chown mobile:mobile /var/mobile/CamViewModels/your_model.onnx
  ```

- 导入后在 App 右上角点 **模型 → 刷新目录**，列表会更新，点选模型行即可切换。
- 可选类别名 sidecar：`<模型名>.names` / `<模型名>.txt` / `<模型名>.labels`（每行一个类别名）；
  80 类输出默认使用 `Payload/app/coco.names`；其他类别数模型使用 `class_0, class_1, ...`。
- 模型输入尺寸自动从 ONNX graph 的 input 维度解析（解析失败时才回退 640×640，日志/面板会显示 `input_source`）。
- 输出格式自动识别：标准 YOLO `(1, 84, 8400)` 等 `(4+类别数, N)` 输出，以及 `(N, 6)` end2end 输出（`x1,y1,x2,y2,score,class`）。

## 4. 使用说明

- 打开 App 后默认进入全屏后摄 720p30 预览；左上角 HUD 显示：
  - 当前模型名
  - 检测帧率（fps）、推理耗时（ms）、目标数量
  - conf / nms 阈值、模型输入尺寸
- 右上角 **模型** 按钮打开面板：
  - 模型列表（当前选中项带 ✓）
  - **刷新目录** / **关闭**
  - **置信度阈值** 滑块（0.05–0.95）
  - **NMS 阈值** 滑块（0.05–0.95）
  - 当前模型信息（输入尺寸及来源、输出形状、格式、类别数及来源、加载/预热耗时）
- 阈值修改立即对后续检测生效，并持久化到 `NSUserDefaults`；上次选择的模型和阈值在下次启动时恢复。
- 检测框为绿色矩形，带 `类别 置信度` 标签；叠加层按预览的 `ResizeAspectFill` 规则映射坐标。
- 检测在独立串行队列中异步执行，相机帧队列只保留最新一帧；推理期间丢弃旧帧，预览始终保持 30fps。

## 5. 日志、调试与卸载

- 运行日志：`<数据容器>/Documents/camview.log`
  记录相机配置、首帧、每 30 帧的预览 fps、模型加载信息、每 5 次检测的检测 fps/总耗时/预处理/推理/后处理/目标数。
- 诊断快照：创建文件 `<数据容器>/Documents/request_snapshot`，下一帧检测会把带框合成图写入
  `<数据容器>/Documents/snapshot.jpg`（仅调试用）。
- 崩溃/内存日志：`/var/mobile/Library/Logs/CrashReporter`。
- 卸载：`dpkg -r com.research.camview`（模型、日志和偏好保存在 App 数据容器中，不随 App 删除）。

## 6. 从源码重新编译

`source/build.sh` 使用设备上的 clang、`iPhoneOS12.4.sdk` 与 `/usr/local/python3` 静态库编译 `main.m` 并签名：

```sh
cd /var/mobile/Downloads/CamView-YOLO/source
sh build.sh                 # 输出 source/CamView
sh build.sh /tmp/CamView   # 指定输出路径
```

核心编译参数：

```
clang -target arm64-apple-ios12.5 -isysroot /opt/theos/sdks/iPhoneOS12.4.sdk -fobjc-arc -O2 \
  -I/usr/local/python3/include/python3.15 \
  -Wl,-force_load,/usr/local/python3/lib/libpython3.15.a -Wl,-export_dynamic \
  -framework UIKit -framework Foundation -framework AVFoundation -framework CoreMedia \
  -framework CoreGraphics -framework CoreVideo -framework QuartzCore -framework CoreFoundation \
  -ldl /usr/lib/libintl.9.dylib -o CamView main.m
ldid -Sentitlements.plist CamView
```

替换二进制后需要重启 App 并保持属主/权限：`chown mobile:admin /Applications/CamView.app/CamView && chmod 755 /Applications/CamView.app/CamView`。

### Payload 运行时说明

- 位于 `/Applications/CamView.app/Payload/`：精简 Python 3.15.3 标准库、NumPy 2.5.2、OpenCV 5.0.0（iOS 12 补丁版 `cv2.abi3.so` + `libchkstk_shim.dylib`）。
- 来源为 `/var/mobile/opencv/.venv`；迁移时已删除测试/无用模块与 `__pycache__`，用 `install_name_tool` 把
  `cv2` 与 NumPy 对 `libchkstk_shim.dylib` 的绝对路径引用改为 `@loader_path` 相对路径，并对所有 `.so`/`.dylib` 执行 `ldid -S` 签名。
- ObjC 主程序通过 `-force_load libpython3.15.a -export_dynamic` 静态链接 CPython 并导出 `_Py*` 符号供扩展模块解析；
  启动时需 `com.apple.private.skip-library-validation` 权限（已写入 `entitlements.plist`）。
- 只修改 `Payload/app/camdet.py` 或 `coco.names` 时，复制到 `/Applications/CamView.app/Payload/app/` 并重启 App 即可，无需重编译二进制。
- `/var/mobile/opencv` 原目录保持未改动。

## 7. 实现概览

- **相机**：`AVCaptureSessionPreset1280x720`、后摄 1280×720@30；`AVCaptureVideoPreviewLayer`（`ResizeAspectFill`、竖屏、隐藏状态栏）；
  `AVCaptureVideoDataOutput` 输出 420f 仅用于检测。
- **内嵌 Python**：主线程 `PyConfig`（`isolated=1`、`home=Payload/python`、`write_bytecode=0`）初始化，向 `sys.path`
  加入 `Payload/site-packages` 与 `Payload/app`，随后 `PyEval_SaveThread()` 释放 GIL；检测 worker 通过
  `PyGILState_Ensure/Release` 调用 `camdet.load_model_json` / `camdet.detect_json`，以 JSON 字符串与 ObjC 交互。
- **检测流程**：`CVPixelBuffer` 的 Y/UV 平面拷贝为紧凑 NV12 → `cv2.cvtColor` 转 BGR → 横向缓冲时 `cv2.rotate(90° CW)`
  得到竖屏正向帧 → 等比缩放 + 居中灰边（114）letterbox 到模型输入尺寸 → `blobFromImage(1/255, swapRB)` →
  `net.forward()` → 向量化后处理（置信度筛选 + `cv2.dnn.NMSBoxes`）→ 按预览 aspect-fill 映射坐标绘制叠加框。
- **异步与一致**：相机帧队列只保留最新 `CVPixelBuffer`；检测 worker 串行取最新帧处理并在推理期间丢弃旧帧；
  模型切换使用 generation 计数，过期检测结果直接丢弃，避免旧模型的框短暂残留。
- **生命周期**：`UIApplicationWillResignActive` 停止 session，`DidBecomeActive` 恢复。

## 8. 实测结果（iPhone 5s / iOS 12.5.8）

| 项目 | 结果 |
| --- | --- |
| 预览 | 稳定 30.0 fps，1280×720@30 后摄，竖屏方向正确 |
| yolo26n.onnx | 加载约 0.37–0.49s（预热约 0.5–0.7s），总耗时约 460–680ms/帧（推理约 410–610ms），检测约 1.5–2.1 fps |
| yolov8n.onnx | 加载约 0.34–0.44s（预热约 0.8–0.9s），总耗时约 0.9–1.2s/帧（推理约 0.8–0.96s），检测约 0.9–1.1 fps |
| 模型切换/刷新 | 面板点击切换 `yolo26n ↔ yolov8n`、SSH 导入新模型后“刷新目录”列出并可安装，均验证通过 |
| 阈值/持久化 | 滑块修改立即生效并写入 `NSUserDefaults`，重启后恢复上次模型与阈值 |
| 真实画面 | 快照确认检测框与笔记本、显示器、水杯等真实目标对齐；竖屏方向正确 |
| 稳定性 | 进程内存约 125MB 稳定；无新增崩溃/Jetsam 日志；SpringBoard 未重启 |

## 9. 已知限制与说明

- iPhone 5s 为 CPU 推理，检测帧率约 1–2 fps；持续运行因机身发热降频会降到约 1.4–1.6 fps（yolo26n）；
  预览独立运行，始终维持 30fps。
- 模型输入尺寸/输出格式按常见 YOLO ONNX 自动推导（输入为静态 4 维 NCHW、输出为 2 维）；非 YOLO 结构或动态 shape
  模型可能加载失败，此时面板显示错误信息且不影响相机预览。
- yolo26n 等轻量模型对部分物体会给出相近类别（例如把显示器识别为 `tv`），属于模型能力范围，可更换更大模型或调整阈值。
- IPA 为非 Apple 签名（ad-hoc + `get-task-allow` + `skip-library-validation`），仅用于越狱环境；推荐使用 deb/install.sh。
- App 数据容器 UUID 可能随重装变化；模型统一通过 `/var/mobile/CamViewModels` 软链访问，`install.sh` 会自动定位并更新软链。
