# 图标生成

`make-icon.swift` 使用 AppKit 绘制原创定位图标，生成 PNG 和各尺寸的 iconset。项目已包含生成后的资源，普通构建无需再次运行。

在项目根目录执行：

```sh
mkdir -p .cache/swift
xcrun swift -module-cache-path .cache/swift scripts/make-icon.swift "$PWD"
iconutil --convert icns --output Assets/AppIcon.icns .cache/AppIcon.iconset
zsh build.sh
```

输出为 `Assets/AppIcon.png`、`Assets/AppIcon.icns`；中间文件位于被 Git 忽略的 `.cache/`。
