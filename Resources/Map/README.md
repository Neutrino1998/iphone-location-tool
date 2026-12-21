# 地图资源

- [Leaflet](https://leafletjs.com/) 1.9.4：JavaScript、CSS 和图片来自官方 npm 包 `https://registry.npmjs.org/leaflet/-/leaflet-1.9.4.tgz`，采用 [BSD-2-Clause](leaflet/LICENSE) 许可。
- 底图来自 [OpenStreetMap](https://www.openstreetmap.org/copyright)，页面始终显示署名。使用标准 HTTPS 瓦片地址，遵守 [瓦片使用政策](https://operations.osmfoundation.org/policies/tiles/)。
- 只请求当前交互视图所需瓦片，使用 WebKit 默认 HTTP 缓存，不做批量下载或离线预取。原生容器设置了带项目地址的 User-Agent。
- `map.js` 与 Swift 的桥接只传递目标坐标、预览半径和加载状态，不连接设备工作进程，也不请求系统定位权限。圆圈仅用于预览，随机落点由 Python 后端在应用时计算。

地图服务可能记录请求区域和网络信息。收藏名称、完整收藏列表与设备信息不会发送给地图服务。
