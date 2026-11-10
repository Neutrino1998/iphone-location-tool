# 定点 · iPhone Location Tool

一个简单的原生 macOS 工具，通过 USB 手动设置 iPhone 的模拟 GPS 位置，并请求停止模拟。SwiftUI 界面，使用 [pymobiledevice3](https://github.com/doronz88/pymobiledevice3) 与设备通信。

- 手动输入 WGS 84 经纬度，或填入纽约自由女神像示例。
- 手动应用模拟位置、手动请求恢复真实定位。
- 识别 USB 设备及开发者模式，支持重新连接后独立请求恢复。
- 没有倒计时、自动恢复、自动重放坐标或 Wi-Fi 设备连接。

## 环境要求

- Apple Silicon Mac，macOS 14+。
- Xcode Command Line Tools（包含 Swift 编译器）。
- Python 3.12 和 [uv](https://docs.astral.sh/uv/)。
- iPhone 已信任这台 Mac，并开启开发者模式。

目前实机验证环境为 macOS 27.2 / iPhone 17 Pro / iOS 27.2，其他组合尚未验证。详见 [兼容性与验证](VALIDATION.md)。

## 从源码构建

```sh
git clone https://github.com/Neutrino1998/iphone-location-tool.git
cd iphone-location-tool
uv venv --python 3.12 .venv
uv pip install --python .venv/bin/python -r requirements.txt
zsh build.sh
```

双击 `build/定点.app` 或 `打开定点.command` 启动。

这是本机构建版本：应用会引用本项目 `.venv` 的绝对路径。移动项目后需要重新构建；只复制 `.app` 到其他电脑不能独立运行。构建使用本地 ad-hoc 签名，无需购买 Apple 开发者会员。

## 使用

1. 用数据线连接并解锁 iPhone，等待工具显示设备信息。
2. 填写 WGS 84 纬度和经度，或点击 **填入纽约示例**。
3. 点击 **应用模拟位置**，在手机地图中查看实际效果。编辑坐标本身不会修改手机。
4. 用完点击 **恢复真实定位**，再在手机地图中确认位置及精度。

恢复按钮可以独立建立新连接并请求清除，不要求原来的模拟会话仍在。重连不会重新应用旧坐标，也不会自动把断开的设备换成另一台。

## 恢复与断线说明

**清除指令发送成功，不等于手机已取得精确的真实位置。** 清除后可能暂时显示旧位置或较大的精度圈。请保持网络可用，在信号较好的地方观察；持续异常时再正常重启 iPhone。当前不能承诺每次立即恢复，相关实测限制见 [验证记录](VALIDATION.md)。

断开连接后是否继续保留模拟位置由设备决定，不承诺离线保持，也不能将拔线作为可靠的恢复方式。断线时工具显示“定位状态未知”。退出工具只关闭连接，不自动发送清除指令；仍在模拟或状态未知时，会提示先手动恢复。

## 实现与本地数据

- SwiftUI 界面通过 stdin/stdout JSON 与 Python 子进程通信，不监听网络端口。
- 一个后台进程只有一个设备会话；只有显式的 `set` / `clear` 操作改变定位。
- 仅连接已经通过 USB 配对的设备，不自动配对或确认信任。
- `.state/` 保存工具缓存和诊断日志，可能包含敏感的配对资料；已从 Git 排除。
- `.venv/`、`.cache/`、`build/` 和个人测试记录同样不会提交。
- 第三方依赖 `pymobiledevice3` 使用 GPL-3.0 许可，详见其 [许可证](https://github.com/doronz88/pymobiledevice3/blob/master/LICENSE)。仓库不包含该依赖的源码或预构建依赖。

## 测试

```sh
.venv/bin/python -m unittest discover -s tests -v
```

自动测试覆盖设备会话与输入校验；实际定位效果仍需使用真实设备确认。
