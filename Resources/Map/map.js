/* Native bridge carries only target coordinates and loading status, never device location. */
'use strict';
const send = (body) => window.webkit.messageHandlers.mapEvents.postMessage(body);
const map = L.map('map', {
  zoomControl: false, worldCopyJump: true, minZoom: 2, maxZoom: 19,
  zoomAnimation: false, markerZoomAnimation: false
});
L.control.zoom({ position: 'topright', zoomInTitle: '放大', zoomOutTitle: '缩小' }).addTo(map);
L.control.scale({ imperial: false, position: 'bottomleft' }).addTo(map);
const tiles = L.tileLayer('https://tile.openstreetmap.org/{z}/{x}/{y}.png', {
  maxZoom: 19, keepBuffer: 1,
  attribution: '&copy; <a href="https://www.openstreetmap.org/copyright">OpenStreetMap contributors</a>'
});
let tileError = false;
tiles.on('loading', () => { tileError = false; });
tiles.on('tileerror', () => { tileError = true; });
tiles.on('load', () => send({ type: 'status', error: tileError ? '部分底图未加载，请检查网络，或拖动地图后重试。仍可使用坐标和收藏。' : null }));
tiles.addTo(map);
const icon = L.divIcon({
  className: 'target-pin', iconSize: [34, 46], iconAnchor: [17, 43], tooltipAnchor: [0, -43],
  html: '<svg viewBox="0 0 34 46" aria-hidden="true"><path d="M17 44C13 38 2 25 2 17a15 15 0 1 1 30 0c0 8-11 21-15 27Z" fill="#f78d27" stroke="white" stroke-width="2"/><circle cx="17" cy="17" r="5" fill="white"/></svg>'
});
let marker = null;
window.setTarget = (latitude, longitude, focus) => {
  if (latitude === null || longitude === null) {
    if (marker) map.removeLayer(marker);
    marker = null;
    return;
  }
  const position = L.latLng(latitude, longitude);
  if (marker) marker.setLatLng(position);
  else marker = L.marker(position, { icon, keyboard: false }).addTo(map)
    .bindTooltip('目标点', { permanent: true, direction: 'top', className: 'target-label' });
  if (focus) map.setView(position, 14, { animate: false });
};
map.on('click', (event) => {
  const position = event.latlng.wrap();
  send({ type: 'pick', latitude: position.lat, longitude: position.lng });
});
send({ type: 'ready' });
