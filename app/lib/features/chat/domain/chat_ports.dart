/// 聊天桥开启时，Bot 的 OneBot 适配器实际监听的内部端口。
///
/// 实例的 WS 端口让给启动器内的代理，SnowLuma 仍然连 WS 端口。内部端口取
/// WS 端口加 10000：落在 18000 段，不与 SnowLuma（3000 / 3001 / 5099）和
/// Bot 的 HTTP 端口（8000）重叠。越界时往回让 20000。
int chatBridgePortFor(int wsPort) {
  final upstream = wsPort + 10000;
  return upstream > 65535 ? upstream - 20000 : upstream;
}
