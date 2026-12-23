/**
 * 播放错误分类与用户可读文案。
 * 优先按错误码/结构化错误判断，未知错误再回退到关键词匹配。
 */
export function describeMpvError(raw: string): string {
  const text: string = raw.trim();
  const lower: string = text.toLowerCase();
  // 超长伪直链（如 base64 网盘令牌被当文件名）：须先于通用 cannot open file 匹配
  if (lower.indexOf('filename too long') >= 0 || lower.indexOf('enametoolong') >= 0) {
    return '播放地址不是可用的媒体直链或过长，请切换线路/解析接口重试';
  }
  // 本地文件路径错误须先于通用 404 匹配，避免路径里含 "not found" 被误报成资源失效
  if (lower.indexOf('cannot open file') >= 0 || lower.indexOf('no such file or directory') >= 0
    || lower.indexOf('permission denied') >= 0) {
    return '本地文件不存在或应用无权限访问';
  }
  if (lower.indexOf('could not resolve host') >= 0
    || lower.indexOf('failed to resolve hostname') >= 0
    || lower.indexOf('network is unreachable') >= 0
    || lower.indexOf('connection refused') >= 0
    || lower.indexOf('no route to host') >= 0
    || lower.indexOf('enotfound') >= 0
    || lower.indexOf('econnrefused') >= 0
    || lower.indexOf('enetunreach') >= 0) {
    return '网络连接失败，请检查网络后重试';
  }
  if (lower.indexOf('timed out') >= 0 || lower.indexOf('timeout') >= 0 || lower.indexOf('etimedout') >= 0) {
    return '加载超时，请重试或切换线路';
  }
  if (lower.indexOf('403') >= 0 || lower.indexOf('forbidden') >= 0) {
    return '资源拒绝访问（403），链接可能已失效或需要登录';
  }
  if (lower.indexOf('404') >= 0 || lower.indexOf('not found') >= 0) {
    return '资源地址不存在或已失效（404）';
  }
  if (lower.indexOf('gl_out_of_memory') >= 0 || lower.indexOf('opengl error') >= 0) {
    return '渲染资源暂时不足，请重试或切换播放内核';
  }
  if (lower.indexOf('decoder') >= 0 || lower.indexOf('unsupported') >= 0
    || lower.indexOf('codec') >= 0 || lower.indexOf('demux') >= 0) {
    return '视频格式暂不支持，可尝试切换线路或切换播放内核';
  }
  if (lower.indexOf('http error 5') >= 0 || lower.indexOf('internal server error') >= 0) {
    return '资源服务器异常，请稍后重试';
  }
  return text.length > 0 ? text : '播放失败，请重试';
}

export function isTransientMpvError(raw: string): boolean {
  const lower: string = raw.toLowerCase();
  return lower.indexOf('could not resolve host') >= 0
    || lower.indexOf('failed to resolve hostname') >= 0
    || lower.indexOf('network is unreachable') >= 0
    || lower.indexOf('connection refused') >= 0
    || lower.indexOf('no route to host') >= 0
    || lower.indexOf('timed out') >= 0
    || lower.indexOf('timeout') >= 0
    || lower.indexOf('etimedout') >= 0
    || lower.indexOf('enetunreach') >= 0
    || lower.indexOf('econnrefused') >= 0
    || lower.indexOf('enotfound') >= 0
    || lower.indexOf('gl_out_of_memory') >= 0
    || lower.indexOf('opengl error') >= 0;
}
