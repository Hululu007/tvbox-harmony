/**
 * D3 受控 Java API 兼容层（沙箱边界内受控扩展）。
 *
 * 真实海阔规则的子页面（Mino / dsx / 河豚 gz46）使用 java.* / javax.* / android.*
 * 互操作完成字节处理、Base64、加密、GZIP 与 HTTP 请求。本文件以纯 JS 外观 +
 * __hiker('javacompat', op, payload) 受控原语实现，所有运算由白名单 Java 类执行；
 * 不提供 java.lang.Runtime / ProcessBuilder / ClassLoader / 反射 / 任意文件访问，
 * 网络仅允许 http/https，且共享 HikerHttp 的 TLS 信任库与响应上限。
 */
(function () {
  function __hikerJavaCompat() {
  function jc(op, payload) {
    var r = __hiker('javacompat', op, payload || {});
    if (typeof r === 'string' && r.indexOf('error:') === 0) throw new Error(r.slice(6));
    return r;
  }
  function hidOf(v) {
    return (v && typeof v === 'object' && v.__hbytes === true) ? (Number(v.__id) | 0) : 0;
  }
  function pathOf(v) {
    if (v && typeof v === 'object') {
      if (v._p !== undefined) return String(v._p);
      if (v._path !== undefined) return String(v._path);
    }
    return String(v);
  }
  function asBytes(v) {
    if (Array.isArray(v)) return v;
    if (hidOf(v)) return jc('bytesToList', { hid: hidOf(v) });
    if (typeof v === 'string') return jc('utf8Bytes', { s: v });
    if (typeof JString !== 'undefined' && v instanceof JString) return jc('utf8Bytes', { s: v._s });
    if (v && typeof v.length === 'number' && typeof v.get === 'function') {
      var out = [], i;
      for (i = 0; i < v.length; i++) out.push(Number(v.get(i)) & 0xff);
      return out;
    }
    if (v && typeof v.length === 'number' && typeof v !== 'function') {
      var a = [], k;
      for (k = 0; k < v.length; k++) a.push(Number(v[k]) & 0xff);
      return a;
    }
    return [];
  }
  function bytesHex(b) {
    var h = '0123456789abcdef', s = '', a = asBytes(b);
    for (var i = 0; i < a.length; i++) {
      var u = a[i] & 0xff;
      s += h.charAt(u >> 4) + h.charAt(u & 15);
    }
    return s;
  }
  function hexBytes(s) {
    var str = String(s || ''), out = [];
    if (str.length % 2) str = '0' + str;
    for (var i = 0; i < str.length; i += 2) out.push(parseInt(str.substr(i, 2), 16) & 0xff);
    return out;
  }
  var BYTE_TYPE = '__hiker_byte__';

  function utf8Decode(bytes) {
    var s = '', i = 0, n = bytes.length, units = [];
    while (i < n) {
      var b = bytes[i++] & 0xff, cp;
      if (b < 0x80) cp = b;
      else if (b >= 0xc0 && b < 0xe0) { cp = ((b & 0x1f) << 6) | (bytes[i++] & 0x3f); }
      else if (b >= 0xe0 && b < 0xf0) { cp = ((b & 0x0f) << 12) | ((bytes[i++] & 0x3f) << 6) | (bytes[i++] & 0x3f); }
      else if (b >= 0xf0) { cp = ((b & 0x07) << 18) | ((bytes[i++] & 0x3f) << 12) | ((bytes[i++] & 0x3f) << 6) | (bytes[i++] & 0x3f); }
      else cp = 0xfffd;
      if (cp > 0xffff) { cp -= 0x10000; units.push(0xd800 + (cp >> 10), 0xdc00 + (cp & 0x3ff)); }
      else units.push(cp);
      if (units.length >= 2048) { s += String.fromCharCode.apply(null, units); units.length = 0; }
    }
    if (units.length) s += String.fromCharCode.apply(null, units);
    return s;
  }
  function utf8Encode(str) {
    var out = [], i, n = str.length;
    for (i = 0; i < n; i++) {
      var c = str.charCodeAt(i);
      if (c >= 0xd800 && c <= 0xdbff && i + 1 < n) {
        var c2 = str.charCodeAt(i + 1);
        if (c2 >= 0xdc00 && c2 <= 0xdfff) { c = 0x10000 + ((c - 0xd800) << 10) + (c2 - 0xdc00); i++; }
      }
      if (c < 0x80) out.push(c);
      else if (c < 0x800) out.push(0xc0 | (c >> 6), 0x80 | (c & 0x3f));
      else if (c < 0x10000) out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f));
      else out.push(0xf0 | (c >> 18), 0x80 | ((c >> 12) & 0x3f), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f));
    }
    return out;
  }
  function charsetName(enc) {
    var e = String(enc || 'UTF-8').toUpperCase().replace(/_/g, '-');
    if (e === 'UTF8') e = 'UTF-8';
    return e;
  }
  var JString = function (s, enc) {
    if (typeof s === 'string') {
      this._s = s;
    } else {
      var b = asBytes(s), e = charsetName(enc);
      if (e === 'UTF-8') this._s = utf8Decode(b);
      else if (e === 'ISO-8859-1' || e === 'US-ASCII' || e === 'ASCII') {
        var a = '';
        for (var i = 0; i < b.length; i++) a += String.fromCharCode(b[i] & 0xff);
        this._s = a;
      } else this._s = jc('utf8String', { b: b });
    }
    this.length = this._s.length;
  };
  JString.prototype.toString = function () { return this._s; };
  JString.prototype.valueOf = function () { return this._s; };
  JString.prototype.toJSON = function () { return this._s; };
  JString.prototype.getBytes = function (enc) {
    var e = charsetName(enc);
    if (e === 'ISO-8859-1' || e === 'US-ASCII' || e === 'ASCII') {
      var out = [];
      for (var i = 0; i < this._s.length; i++) out.push(this._s.charCodeAt(i) & 0xff);
      return out;
    }
    return utf8Encode(this._s);
  };

  var JInteger = function (v) { this._v = Number(v) | 0; };
  JInteger.prototype.byteValue = function () { return (this._v << 24) >> 24; };
  JInteger.prototype.intValue = function () { return this._v; };
  JInteger.toString = function (v) { return String(Number(v) | 0); };
  JInteger.toHexString = function (v) { return (Number(v) >>> 0).toString(16); };

  var JStringBuilder = function () { this._s = ''; };
  JStringBuilder.prototype.append = function (v) { this._s += String(v == null ? 'null' : v); return this; };
  JStringBuilder.prototype.toString = function () { return this._s; };

  var JBigInteger = function (a, b) {
    if (typeof a === 'number' && b && typeof b.nextBytes === 'function') {
      this._hex = jc('bigint', { mode: 'random', bits: a });
    } else if (typeof a === 'number' && b && b.length !== undefined) {
      this._hex = jc('bigint', { mode: 'fromBytes', signum: a, b: asBytes(b) });
    } else if (typeof a === 'string' && typeof b === 'number') {
      this._hex = jc('bigint', { mode: 'fromHex', hex: a });
    } else if (typeof a === 'string') {
      // BigInteger(String) 默认十进制；"0x"/"-" 前缀按 Java 语义处理
      var sv = String(a).trim(), neg = false;
      if (sv.charAt(0) === '-') { neg = true; sv = sv.slice(1); }
      var dec = /^[0-9]+$/.test(sv);
      var hex = dec ? jc('bigint', { mode: 'fromDec', dec: sv }) : sv;
      if (neg && hex !== '0') hex = '-' + hex;
      this._hex = hex;
    } else if (typeof a === 'number') {
      this._hex = jc('bigint', { mode: 'fromDec', dec: String(Math.trunc(a)) });
    } else {
      this._hex = '0';
    }
  };
  JBigInteger.ONE = new JBigInteger('1');
  JBigInteger.ZERO = new JBigInteger('0');
  JBigInteger.TEN = new JBigInteger('10');
  JBigInteger.prototype.intValue = function () { return Number(jc('bigint', { mode: 'toDec', a: this._hex })) | 0; };
  JBigInteger.prototype.testBit = function (n) {
    return !!jc('bigint', { mode: 'testBit', a: this._hex, n: Number(n) });
  };
  JBigInteger.prototype.divide = function (o) {
    return new JBigInteger(jc('bigint', { mode: 'divide', a: this._hex, b: o._hex }), 16);
  };
  JBigInteger.prototype.toString = function (radix) {
    return radix === 16 ? this._hex : String(jc('bigint', { mode: 'toDec', a: this._hex }));
  };
  JBigInteger.prototype.toByteArray = function () {
    return jc('bigint', { mode: 'toBytes', a: this._hex });
  };
  JBigInteger.prototype.add = function (o) {
    return new JBigInteger(jc('bigint', { mode: 'add', a: this._hex, b: o._hex }), 16);
  };
  JBigInteger.prototype.subtract = function (o) {
    return new JBigInteger(jc('bigint', { mode: 'subtract', a: this._hex, b: o._hex }), 16);
  };
  JBigInteger.prototype.multiply = function (o) {
    return new JBigInteger(jc('bigint', { mode: 'multiply', a: this._hex, b: o._hex }), 16);
  };
  JBigInteger.prototype.mod = function (o) {
    return new JBigInteger(jc('bigint', { mode: 'mod', a: this._hex, b: o._hex }), 16);
  };
  JBigInteger.prototype.modPow = function (e, m) {
    return new JBigInteger(jc('bigint', { mode: 'modPow', a: this._hex, b: e._hex, m: m._hex }), 16);
  };

  var JSecureRandom = function () {};
  JSecureRandom.prototype.nextBytes = function (arr) {
    var r = jc('randomBytes', { n: arr.length });
    for (var i = 0; i < arr.length; i++) arr[i] = r[i];
  };

  var JByteArrayOutputStream = function () { this._bid = jc('bosNew', {}); this._b = null; };
  JByteArrayOutputStream.prototype.write = function (arr, off, len) {
    var o = off === undefined ? 0 : Number(off);
    var h = hidOf(arr);
    if (h) {
      var total = (arr.length !== undefined) ? Number(arr.length) : 0;
      var n = len === undefined ? total - o : Number(len);
      jc('bosWrite', { bid: this._bid, hid: h, off: o, len: n });
      return;
    }
    var a = asBytes(arr);
    var n2 = len === undefined ? a.length - o : Math.min(Number(len), a.length - o);
    if (n2 > 0) jc('bosWrite', { bid: this._bid, data: a.slice(o, o + n2), off: 0, len: n2 });
  };
  JByteArrayOutputStream.prototype.size = function () { return Number(jc('bosSize', { bid: this._bid })); };
  JByteArrayOutputStream.prototype.toByteArray = function () { return jc('bosToBytes', { bid: this._bid }); };
  JByteArrayOutputStream.prototype.toString = function (enc) { return jc('bosString', { bid: this._bid }); };
  JByteArrayOutputStream.prototype.close = function () {};
  JByteArrayOutputStream.prototype.flush = function () {};

  var JByteArrayInputStream = function (arr) {
    this._b = asBytes(arr);
    this._p = 0;
  };
  JByteArrayInputStream.prototype.read = function (buf, off, len) {
    if (this._p >= this._b.length) return -1;
    if (!buf) return this._b[this._p++] & 0xff;
    var o = off === undefined ? 0 : Number(off);
    var n = Math.min(len === undefined ? buf.length - o : Number(len), this._b.length - this._p);
    if (n <= 0) return 0;
    for (var i = 0; i < n; i++) buf[o + i] = this._b[this._p + i];
    this._p += n;
    return n;
  };
  JByteArrayInputStream.prototype.available = function () { return this._b.length - this._p; };
  JByteArrayInputStream.prototype.close = function () {};

  var JGzipInputStream = function (src) {
    var data = (src && src._b !== undefined) ? src._b : (typeof src === 'string' ? jc('utf8Bytes', { s: src }) : asBytes(src));
    this._d = jc('gzip', { b: data });
    this._p = 0;
  };
  JGzipInputStream.prototype.read = function (buf, off, len) {
    if (this._p >= this._d.length) return -1;
    if (!buf) return this._d[this._p++] & 0xff;
    var o = off === undefined ? 0 : Number(off);
    var n = Math.min(len === undefined ? buf.length - o : Number(len), this._d.length - this._p);
    if (n <= 0) return 0;
    for (var i = 0; i < n; i++) buf[o + i] = this._d[this._p + i];
    this._p += n;
    return n;
  };
  JGzipInputStream.prototype.close = function () {};

  var JGzipOutputStream = function (baos) {
    this._baos = baos;
    this._chunks = [];
    this._closed = false;
  };
  JGzipOutputStream.prototype.write = function (arr, off, len) {
    var a = asBytes(arr), o = off === undefined ? 0 : Number(off);
    var n = len === undefined ? a.length - o : Number(len);
    for (var i = 0; i < n; i++) this._chunks.push(a[o + i] & 0xff);
  };
  JGzipOutputStream.prototype.finish = function () {
    if (this._closed) return;
    this._closed = true;
    var gz = jc('gzipEncode', { data: this._chunks });
    if (this._baos && typeof this._baos.write === 'function') this._baos.write(gz, 0, gz.length);
  };
  JGzipOutputStream.prototype.close = function () { this.finish(); };
  JGzipOutputStream.prototype.flush = function () {};

  var JBase64Encoder = function () {};
  JBase64Encoder.prototype.encodeToString = function (b) { return jc('base64Encode', { b: asBytes(b) }); };
  var JBase64Decoder = function () {};
  JBase64Decoder.prototype.decode = function (s) { return jc('base64Decode', { s: String(s) }); };
  function JBase64UrlEncoder() {}
  JBase64UrlEncoder.prototype.withoutPadding = function () { return this; };
  JBase64UrlEncoder.prototype.encodeToString = function (b) {
    var h = hidOf(b);
    return h ? jc('base64UrlEncode', { bHid: h, b: [] }) : jc('base64UrlEncode', { b: asBytes(b) });
  };
  JBase64UrlEncoder.prototype.encode = function (b) {
    return asBytes(this.encodeToString(b));
  };
  function JBase64UrlDecoder() {}
  JBase64UrlDecoder.prototype.decode = function (s) { return jc('base64UrlDecode', { s: String(s) }); };
  var JBase64 = {
    NO_WRAP: 2, DEFAULT: 0, NO_PADDING: 1, CRLF: 4, URL_SAFE: 8,
    getEncoder: function () { return new JBase64Encoder(); },
    getDecoder: function () { return new JBase64Decoder(); },
    getUrlEncoder: function () { return new JBase64UrlEncoder(); },
    getUrlDecoder: function () { return new JBase64UrlDecoder(); },
    encodeToString: function (b, flags) { var h = hidOf(b); return h ? jc('base64Encode', { b: jc('bytesToList', { hid: h }) }) : jc('base64Encode', { b: asBytes(b) }); },
    decode: function (s, flags) { return jc('base64Decode', { s: String(s) }); },
    decodeToString: function (s, flags) { return jc('utf8String', { b: jc('base64Decode', { s: String(s) }) }); }
  };

  var JECGenParameterSpec = function (name) { this.name = String(name || ''); };
  var JECParameterSpec = function () {};
  var JECPoint = function (x, y) { this._xHex = x && x._hex; this._yHex = y && y._hex; };
  var JECPublicKeySpec = function (pt, spec) { this.point = pt; };

  var JSecretKeySpec = function (key, alg) {
    this._key = asBytes(key);
    this.__secret = this._key;
    this._alg = String(alg || '');
  };
  var JIvParameterSpec = function (iv) { this.iv = asBytes(iv); this.__iv = this.iv; };
  var JGCMParameterSpec = function (tagLen, iv) {
    this.tagLen = Number(tagLen);
    this.iv = asBytes(iv);
    this.__iv = this.iv;
    this.__tagLen = this.tagLen;
  };

  // java.nio.ByteBuffer（纯内存字节数组外观）
  var JByteBuffer = function (arr) {
    this._b = arr;
    this._pos = 0;
    this._limit = (arr && arr.length !== undefined) ? Number(arr.length) : 0;
    this._order = 'BIG_ENDIAN';
  };
  JByteBuffer.allocate = function (n) {
    var k = Math.max(0, Math.min(160 * 1024 * 1024, Number(n) || 0));
    return new JByteBuffer(jc('bytesAlloc', { n: k }));
  };
  JByteBuffer.wrap = function (arr) { return new JByteBuffer(arr); };
  JByteBuffer.prototype.order = function (o) { this._order = String(o && o._order || o || 'BIG_ENDIAN'); return this; };
  JByteBuffer.prototype.capacity = function () { return this._b.length; };
  JByteBuffer.prototype.limit = function (v) {
    if (v === undefined) return this._limit;
    this._limit = Math.min(this._b.length, Math.max(0, Number(v) || 0));
    return this;
  };
  JByteBuffer.prototype.position = function (v) {
    if (v === undefined) return this._pos;
    this._pos = Math.min(this._limit, Math.max(0, Number(v) || 0));
    return this;
  };
  JByteBuffer.prototype.flip = function () { this._limit = this._pos; this._pos = 0; return this; };
  JByteBuffer.prototype.clear = function () { this._pos = 0; this._limit = this._b.length; return this; };
  JByteBuffer.prototype.put = function (a, off, len) {
    if (typeof a === 'number') { if (this._pos < this._limit) this._b[this._pos++] = a & 0xff; return this; }
    var src = asBytes(a), s = off || 0, n = len === undefined ? src.length - s : Number(len);
    for (var i = 0; i < n && this._pos < this._limit; i++) this._b[this._pos++] = src[s + i];
    return this;
  };
  JByteBuffer.prototype.get = function (a, off, len) {
    if (a === undefined) return this._pos < this._limit ? this._b[this._pos++] : -1;
    var s = off || 0, n = len === undefined ? a.length - s : Number(len);
    for (var i = 0; i < n && this._pos < this._limit; i++) a[s + i] = this._b[this._pos++];
    return this;
  };
  JByteBuffer.prototype.array = function () { return this._b; };
  JByteBuffer.prototype.remaining = function () { return Math.max(0, this._limit - this._pos); };

  // java.net.URL / HttpURLConnection：仅 http/https，统一走受控字节网络原语
  function JInputStream(src) {
    if (typeof src === 'number') {
      this._sid = src;
      this._d = null;
      this._p = 0;
    } else {
      this._sid = 0;
      this._d = asBytes(src);
      this._p = 0;
    }
  }
  JInputStream.prototype.read = function (buf, off, len) {
    if (this._sid) {
      var h = hidOf(buf);
      if (h) {
        var ho = off === undefined ? 0 : Number(off);
        var hn = len === undefined ? (Number(buf.length) - ho) : Number(len);
        return Number(jc('streamRead', { sid: this._sid, hid: h, off: ho, len: hn }));
      }
      if (buf === undefined || buf === null) return Number(jc('streamReadByte', { sid: this._sid }));
      var some = jc('streamReadSome', { sid: this._sid, max: 1024 });
      if (some === null) return -1;
      var oo = off === undefined ? 0 : Number(off);
      var lim = len === undefined ? (buf.length - oo) : Number(len);
      var cnt = Math.min(some.length, lim);
      if (cnt <= 0) return -1;
      for (var k = 0; k < cnt; k++) buf[oo + k] = some[k];
      return cnt;
    }
    if (this._p >= this._d.length) return -1;
    if (!buf) return this._d[this._p++] & 0xff;
    var o = off === undefined ? 0 : Number(off);
    var n = Math.min(len === undefined ? buf.length - o : Number(len), this._d.length - this._p);
    if (n <= 0) return 0;
    for (var i = 0; i < n; i++) buf[o + i] = this._d[this._p + i];
    this._p += n;
    return n;
  };
  JInputStream.prototype.available = function () {
    if (this._sid) return 1;
    return Math.max(0, this._d.length - this._p);
  };
  JInputStream.prototype.close = function () {
    if (this._sid) {
      try { jc('streamClose', { sid: this._sid }); } catch (e) {}
      this._sid = 0;
    }
  };

  function JOutputStream(conn) { this._c = conn; }
  JOutputStream.prototype.write = function (a, off, len) {
    var src = asBytes(a), s = off === undefined ? 0 : Number(off);
    var n = len === undefined ? src.length - s : Number(len);
    for (var i = 0; i < n; i++) this._c._body.push(src[s + i]);
  };
  JOutputStream.prototype.flush = function () {};
  JOutputStream.prototype.close = function () {};

  function httpReason(status) {
    var reasons = {
      200: 'OK', 201: 'Created', 204: 'No Content', 206: 'Partial Content',
      301: 'Moved Permanently', 302: 'Found', 303: 'See Other', 304: 'Not Modified',
      307: 'Temporary Redirect', 308: 'Permanent Redirect',
      400: 'Bad Request', 401: 'Unauthorized', 403: 'Forbidden', 404: 'Not Found',
      405: 'Method Not Allowed', 408: 'Request Timeout', 409: 'Conflict',
      410: 'Gone', 413: 'Payload Too Large', 415: 'Unsupported Media Type',
      429: 'Too Many Requests', 500: 'Internal Server Error',
      501: 'Not Implemented', 502: 'Bad Gateway', 503: 'Service Unavailable',
      504: 'Gateway Timeout'
    };
    return reasons[Number(status)] || ('HTTP ' + status);
  }

  function JHttpURLConnection(url) {
    this._url = String(url);
    this._method = 'GET';
    this._headers = {};
    this._connectTimeout = 10000;
    this._readTimeout = 10000;
    this._body = [];
    this._status = 0;
    this._resp = null;
    this._bodyBytes = null;
    this._fetched = false;
  }
  JHttpURLConnection.prototype.setRequestMethod = function (m) { this._method = String(m || 'GET').toUpperCase(); };
  JHttpURLConnection.prototype.setConnectTimeout = function (t) { this._connectTimeout = Number(t) || 10000; };
  JHttpURLConnection.prototype.setReadTimeout = function (t) { this._readTimeout = Number(t) || 10000; };
  JHttpURLConnection.prototype.setInstanceFollowRedirects = function () {};
  JHttpURLConnection.prototype.getInstanceFollowRedirects = function () { return true; };
  JHttpURLConnection.prototype.setRequestProperty = function (k, v) { if (k) this._headers[String(k)] = String(v); };
  JHttpURLConnection.prototype.addRequestProperty = function (k, v) { this.setRequestProperty(k, v); };
  JHttpURLConnection.prototype.setDoOutput = function () {};
  JHttpURLConnection.prototype.setDoInput = function () {};
  JHttpURLConnection.prototype.setUseCaches = function () {};
  JHttpURLConnection.prototype.setDefaultUseCaches = function () {};
  JHttpURLConnection.prototype.setAllowUserInteraction = function () {};
  JHttpURLConnection.prototype.setFixedLengthStreamingMode = function () {};
  JHttpURLConnection.prototype.setChunkedStreamingMode = function () {};
  JHttpURLConnection.prototype.connect = function () { this.getResponseCode(); };
  JHttpURLConnection.prototype.usingProxy = function () { return false; };
  JHttpURLConnection.prototype.getOutputStream = function () { return new JOutputStream(this); };
  JHttpURLConnection.prototype.getResponseCode = function () {
    if (this._resp !== null) return this._status;
    var r = jc('httpBytes', {
      url: this._url,
      method: this._method,
      headers: this._headers,
      body: this._body,
      timeout: Math.min(60000, Math.max(this._connectTimeout, this._readTimeout))
    });
    this._resp = (r && typeof r === 'object' && r.bodyHex !== undefined) ? r : { status: 0, bodyHex: '', headers: {} };
    this._status = Number(this._resp.status) || 0;
    this._bodyBytes = hexBytes(this._resp.bodyHex);
    this._fetched = true;
    return this._status;
  };
  JHttpURLConnection.prototype.getInputStream = function () {
    // 已经通过 getResponseCode 读到完整响应体时直接复用，避免同一请求重发第二次
    if (this._fetched && this._bodyBytes !== null) return new JInputStream(this._bodyBytes);
    if (!this._sid) {
      var r = jc('streamOpen', {
        url: this._url,
        method: this._method,
        headers: this._headers,
        body: this._body,
        connectTimeout: this._connectTimeout,
        readTimeout: this._readTimeout
      });
      this._status = Number(r && r.status) || 0;
      this._resp = { status: this._status, headers: (r && r.headers) || {}, bodyHex: '' };
      this._sid = Number(r && r.sid) || 0;
    }
    return new JInputStream(this._sid);
  };
  JHttpURLConnection.prototype.getErrorStream = function () {
    if (this._fetched && this._bodyBytes !== null) return new JInputStream(this._bodyBytes);
    return this.getInputStream();
  };
  JHttpURLConnection.prototype.getContentLength = function () {
    var v = this.getHeaderField('Content-Length');
    return v === null ? -1 : (Number(v) || -1);
  };
  JHttpURLConnection.prototype.getContentLengthLong = function () { return Number(this.getHeaderField('Content-Length')) || -1; };
  JHttpURLConnection.prototype.getContentType = function () { return this.getHeaderField('Content-Type'); };
  /** 兼容 Java List<String> 的最小列表（支持 [i] / get(i) / size()） */
  function JHeaderList(values) {
    for (var i = 0; i < values.length; i++) this[i] = values[i];
    this.length = values.length;
  }
  JHeaderList.prototype.get = function (i) { return this[Number(i)]; };
  JHeaderList.prototype.size = function () { return this.length; };

  JHttpURLConnection.prototype.getResponseMessage = function () { return httpReason(this._status); };
  JHttpURLConnection.prototype.getHeaderField = function (k) {
    this.getResponseCode();
    if (k == null) return httpReason(this._status) + ' (' + this._status + ')';
    var h = this._resp.headers || {}, lk = String(k).toLowerCase();
    for (var key in h) {
      if (String(key).toLowerCase() !== lk) continue;
      var hv = h[key];
      if (Object.prototype.toString.call(hv) === '[object Array]') return hv.join(', ');
      return String(hv);
    }
    return null;
  };
  JHttpURLConnection.prototype.getHeaderFields = function () {
    this.getResponseCode();
    // Java 契约：Map<String, List<String>>，null 键为状态行
    var raw = this._resp.headers || {}, out = {};
    out[null] = new JHeaderList([this.getHeaderField(null)]);
    for (var key in raw) {
      if (Object.prototype.hasOwnProperty.call(raw, key)) out[String(key).toLowerCase()] = new JHeaderList([String(raw[key])]);
    }
    out.get = function (k) {
      if (k == null) return out[null];
      var lk = String(k).toLowerCase();
      return Object.prototype.hasOwnProperty.call(out, lk) ? out[lk] : null;
    };
    return out;
  };
  JHttpURLConnection.prototype.disconnect = function () {
    if (this._sid) { try { jc('streamClose', { sid: this._sid }); } catch (e) {} this._sid = 0; }
  };
  var JURL = function (url) { this._url = String(url == null ? '' : url); };
  JURL.prototype.openConnection = function () {
    if (!/^https?:\/\//i.test(this._url)) throw new Error('仅允许 http/https 网络请求');
    return new JHttpURLConnection(this._url);
  };
  JURL.prototype.openStream = function () { return this.openConnection().getInputStream(); };
  JURL.prototype.toString = function () { return this._url; };

  function JThread(fn) { this._fn = fn; }
  JThread.prototype.start = function () { /* 沙箱不开放后台线程：跳过异步预热/刷新 */ };
  JThread.prototype.run = function () {};
  JThread.prototype.join = function () {};
  JThread.prototype.interrupt = function () {};
  JThread.prototype.isAlive = function () { return false; };
  JThread.sleep = function (ms) {};

  function JFileOf(p) {
    var raw = (p && p._p !== undefined) ? p._p : (p && p._path !== undefined ? p._path : String(p == null ? '' : p));
    this._p = String(jc('fileCheck', { p: raw }));
  }
  JFileOf._raw = function (abs) {
    var f = Object.create(JFileOf.prototype);
    f._p = String(abs);
    return f;
  };
  JFileOf.createTempFile = function (prefix, suffix) {
    return JFileOf._raw(String(jc('fileTemp', {
      prefix: String(prefix == null ? 'tmp' : prefix),
      suffix: String(suffix == null ? '' : suffix)
    })));
  };
  JFileOf.prototype.toString = function () { return this._p; };
  JFileOf.prototype.getPath = function () { return this._p; };
  JFileOf.prototype.getAbsolutePath = function () { return this._p; };
  JFileOf.prototype.getCanonicalPath = function () { return this._p; };
  JFileOf.prototype.getName = function () {
    var p = this._p, i = Math.max(p.lastIndexOf('/'), p.lastIndexOf('\\'));
    return i >= 0 ? p.substring(i + 1) : p;
  };
  JFileOf.prototype.exists = function () { return !!jc('fileStat', { p: this._p }).exists; };
  JFileOf.prototype.isFile = function () { return !!jc('fileStat', { p: this._p }).isFile; };
  JFileOf.prototype.isDirectory = function () { return !!jc('fileStat', { p: this._p }).isDirectory; };
  JFileOf.prototype.length = function () { return Number(jc('fileStat', { p: this._p }).length) || 0; };
  JFileOf.prototype.getUsableSpace = function () { return Number(jc('fileStat', { p: this._p }).usableSpace) || 0; };
  JFileOf.prototype.delete = function () { return !!jc('fileDelete', { p: this._p }); };
  JFileOf.prototype.deleteOnExit = function () {};
  JFileOf.prototype.mkdirs = function () { return !!jc('fileMkdirs', { p: this._p }); };
  JFileOf.prototype.mkdir = function () { return this.mkdirs(); };
  JFileOf.prototype.renameTo = function (to) { return !!jc('fileRename', { p: this._p, to: pathOf(to) }); };
  JFileOf.prototype.listFiles = function () {
    var arr = jc('fileList', { p: this._p }) || [], out = [];
    for (var i = 0; i < arr.length; i++) out.push(JFileOf._raw(arr[i]));
    return out;
  };
  JFileOf.prototype.getParentFile = function () {
    var i = this._p.lastIndexOf('/');
    if (i <= 0) return null;
    try { return JFileOf._raw(this._p.substring(0, i)); } catch (e) { return null; }
  };
  JFileOf.prototype.getParent = function () { var f = this.getParentFile(); return f ? f._p : null; };

  function JFileOutputStream(f) {
    var raw = (f && f._p !== undefined) ? f._p : String(f);
    this._p = String(jc('fileCheck', { p: raw }));
    this._opened = false;
  }
  JFileOutputStream.prototype.write = function (a, off, len) {
    var o = off === undefined ? 0 : Number(off);
    var h = hidOf(a);
    if (h) {
      var tl = (a.length !== undefined) ? Number(a.length) : 0;
      var n = len === undefined ? tl - o : Number(len);
      jc('fileWriteBytes', { p: this._p, append: this._opened, hid: h, off: o, len: n });
      this._opened = true;
      return;
    }
    if (typeof a === 'number') {
      jc('fileWriteBytes', { p: this._p, append: this._opened, data: [a & 0xff], off: 0, len: 1 });
      this._opened = true;
      return;
    }
    var arr = asBytes(a);
    var n2 = len === undefined ? arr.length - o : Number(len);
    if (n2 < 0) n2 = 0;
    if (n2 > 0) jc('fileWriteBytes', { p: this._p, append: this._opened, data: arr.slice(o, o + n2), off: 0, len: n2 });
    else if (!this._opened) jc('fileWriteBytes', { p: this._p, append: false, data: [], off: 0, len: 0 });
    this._opened = true;
  };
  JFileOutputStream.prototype.flush = function () {};
  JFileOutputStream.prototype.close = function () {};

  var JFiles = {
    readAllBytes: function (p) { return jc('fileReadBytes', { p: pathOf(p) }); },
    write: function (p, buf) {
      var h = hidOf(buf);
      if (h) return jc('fileWriteBytes', { p: pathOf(p), append: false, hid: h, off: 0, len: Number(buf.length) || 0 });
      var a = asBytes(buf);
      return jc('fileWriteBytes', { p: pathOf(p), append: false, data: a, off: 0, len: a.length });
    },
    copy: function (a, b) { jc('fileCopy', { p: pathOf(a), to: pathOf(b) }); return pathOf(b); },
    exists: function (p) { return !!jc('fileStat', { p: pathOf(p) }).exists; },
    delete: function (p) { return !!jc('fileDelete', { p: pathOf(p) }); }
  };
  var JPaths = {
    get: function () {
      var parts = [];
      for (var i = 0; i < arguments.length; i++) {
        var v = arguments[i];
        parts.push(v && v._path !== undefined ? String(v._path) : String(v));
      }
      var joined = parts.join('/');
      return { _path: joined, toString: function () { return joined; } };
    }
  };

  // java.util.zip.Deflater / Inflater：按 Java 流式语义包装原生原语
  function JDeflater(level, nowrap) {
    this._level = (level === undefined || level === null) ? -1 : Number(level);
    this._nowrap = !!nowrap;
    this._in = [];
    this._out = null;
    this._pos = 0;
  }
  JDeflater.prototype.setInput = function (b, off, len) {
    var src = asBytes(b), o = off === undefined ? 0 : Number(off);
    var n = len === undefined ? src.length - o : Number(len);
    for (var i = 0; i < n; i++) this._in.push(src[o + i] & 0xff);
  };
  JDeflater.prototype.finish = function () {};
  JDeflater.prototype.deflate = function (buf, off, len) {
    if (this._out === null) this._out = jc('deflateBytes', { data: this._in, level: this._level < 0 ? -1 : this._level, raw: this._nowrap ? 1 : 0 });
    var o = off === undefined ? 0 : Number(off);
    var max = len === undefined ? (Math.min(Number(buf.length) || 0, 8192) - o) : Number(len);
    var remain = this._out.length - this._pos;
    var n = Math.max(0, Math.min(remain, max));
    for (var i = 0; i < n; i++) buf[o + i] = this._out[this._pos + i];
    this._pos += n;
    return n;
  };
  JDeflater.prototype.finished = function () { return this._out !== null && this._pos >= this._out.length; };
  JDeflater.prototype.end = function () {};
  JDeflater.prototype.reset = function () { this._in = []; this._out = null; this._pos = 0; };

  function JInflater(nowrap) {
    this._nowrap = !!nowrap;
    this._in = [];
    this._out = null;
    this._pos = 0;
  }
  JInflater.prototype.setInput = function (b, off, len) {
    var src = asBytes(b), o = off === undefined ? 0 : Number(off);
    var n = len === undefined ? src.length - o : Number(len);
    for (var i = 0; i < n; i++) this._in.push(src[o + i] & 0xff);
  };
  JInflater.prototype.inflate = function (buf, off, len) {
    if (this._out === null) this._out = jc('inflateBytes', { data: this._in, raw: this._nowrap ? 1 : 0 });
    var o = off === undefined ? 0 : Number(off);
    var max = len === undefined ? (Math.min(Number(buf.length) || 0, 8192) - o) : Number(len);
    var remain = this._out.length - this._pos;
    var n = Math.max(0, Math.min(remain, max));
    for (var i = 0; i < n; i++) buf[o + i] = this._out[this._pos + i];
    this._pos += n;
    return n;
  };
  JInflater.prototype.finished = function () { return this._out !== null && this._pos >= this._out.length; };
  JInflater.prototype.needsInput = function () { return this._out === null || this._pos >= this._out.length; };
  JInflater.prototype.needsDictionary = function () { return false; };
  JInflater.prototype.end = function () {};
  JInflater.prototype.reset = function () { this._in = []; this._out = null; this._pos = 0; };

  var J = {
    lang: {
      Byte: { TYPE: BYTE_TYPE },
      Integer: JInteger,
      String: JString,
      StringBuilder: JStringBuilder,
      System: {
        arraycopy: function (src, sp, dst, dp, len) {
          var s = Number(sp) || 0, d = Number(dp) || 0, l = Number(len) || 0;
          var dh = hidOf(dst);
          if (dh) {
            var sh = hidOf(src);
            if (sh) return jc('arrayCopy', { sHid: sh, sp: s, dHid: dh, dp: d, len: l });
            return jc('arrayCopy', { sArr: asBytes(src), sp: s, dHid: dh, dp: d, len: l });
          }
          var srcHid = hidOf(src);
          if (srcHid) {
            var seg = jc('bytesToList', { hid: srcHid, off: s, len: l });
            for (var k = 0; k < seg.length; k++) dst[d + k] = seg[k];
            return;
          }
          for (var i = 0; i < l; i++) dst[d + i] = src[s + i];
        },
        currentTimeMillis: function () { return Date.now(); },
        nanoTime: function () { return Date.now() * 1000000; },
        gc: function () {}
      },
      Thread: JThread,
      reflect: {
        Array: {
          newInstance: function (type, n) {
            if (n && typeof n === 'object' && n.length !== undefined) {
              // 多维数组：返回由外层维度递归构造的数组
              var dims = [], i0;
              for (i0 = 0; i0 < n.length; i0++) dims.push(Number(n[i0]) || 0);
              function build(dep) {
                var out = new Array(Math.max(0, dims[dep] || 0));
                for (var q = 0; q < out.length; q++) out[q] = dep + 1 < dims.length ? build(dep + 1) : null;
                return out;
              }
              return build(0);
            }
            var len = Math.max(0, Math.min(160 * 1024 * 1024, Number(n) || 0));
            if (type === BYTE_TYPE) return jc('bytesAlloc', { n: len });
            if (type === '__hiker_int__' || type === JInteger || type === Number) {
              var a = new Array(len);
              for (var i = 0; i < len; i++) a[i] = 0;
              return a;
            }
            if (type === JString || type === String) {
              var sa = new Array(len);
              for (var j = 0; j < len; j++) sa[j] = null;
              return sa;
            }
            throw new Error('unsupported array type');
          }
        }
      },
      Math: { BigInteger: JBigInteger }
    },
    io: {
      ByteArrayInputStream: JByteArrayInputStream,
      ByteArrayOutputStream: JByteArrayOutputStream,
      File: JFileOf,
      FileOutputStream: JFileOutputStream
    },
    util: {
      Base64: JBase64,
      Arrays: {
        copyOfRange: function (a, from, to) {
          var src = asBytes(a), f = Math.max(0, Number(from) || 0), t = Number(to);
          if (isNaN(t)) t = src.length;
          return Array.prototype.slice.call(src, f, Math.max(f, t));
        },
        copyOf: function (a, n) {
          var src = asBytes(a), len = Math.max(0, Math.min(1 << 20, Number(n) || 0));
          var out = new Array(len);
          for (var i = 0; i < len; i++) out[i] = i < src.length ? src[i] : 0;
          return out;
        },
        fill: function (a, v) {
          var dst = asBytes(a);
          for (var i = 0; i < dst.length; i++) dst[i] = v;
          return dst;
        }
      },
      UUID: {
        randomUUID: function () {
          var h = '';
          for (var i = 0; i < 32; i++) h += Math.floor(Math.random() * 16).toString(16);
          return h.slice(0, 8) + '-' + h.slice(8, 12) + '-4' + h.slice(13, 16)
            + '-a' + h.slice(17, 20) + '-' + h.slice(20, 32);
        }
      },
      zip: { GZIPInputStream: JGzipInputStream, GZIPOutputStream: JGzipOutputStream, Deflater: JDeflater, Inflater: JInflater },
      concurrent: {
        CountDownLatch: function (n) {
          this._n = Number(n) || 0;
        },
        TimeUnit: { SECONDS: 'SECONDS', MILLISECONDS: 'MILLISECONDS' }
      }
    },
    net: { URL: JURL, HttpURLConnection: JHttpURLConnection },
    nio: {
      ByteBuffer: JByteBuffer,
      IntBuffer: {
        allocate: function (n) {
          var len = Math.max(0, Math.min(1 << 22, Number(n) || 0));
          var arr = new Array(len);
          for (var i = 0; i < len; i++) arr[i] = 0;
          return { array: function () { return arr; }, get: function (i) { return arr[i]; }, put: function (i, v) { arr[i] = v; } };
        }
      },
      file: {
        Files: JFiles,
        Paths: JPaths,
        StandardCopyOption: { REPLACE_EXISTING: 'REPLACE_EXISTING', COPY_ATTRIBUTES: 'COPY_ATTRIBUTES' }
      },
      ByteOrder: { BIG_ENDIAN: { _order: 'BIG_ENDIAN' }, LITTLE_ENDIAN: { _order: 'LITTLE_ENDIAN' } },
      charset: { StandardCharsets: { UTF_8: 'UTF-8' } }
    },
    math: { BigInteger: JBigInteger },
    security: {
      SecureRandom: JSecureRandom,
      MessageDigest: {
        getInstance: function (alg) {
          var a = String(alg || '');
          return { digest: function (b) { return jc('digest', { alg: a, b: asBytes(b) }); } };
        }
      },
      AlgorithmParameters: {
        getInstance: function (alg) {
          if (String(alg) !== 'EC') throw new Error('unsupported AlgorithmParameters');
          return {
            init: function (spec) {},
            getParameterSpec: function (cls) { return new JECParameterSpec(); }
          };
        }
      },
      KeyPairGenerator: {
        getInstance: function (alg) {
          if (String(alg) !== 'EC') throw new Error('unsupported KeyPairGenerator');
          return {
            initialize: function (spec) {},
            generateKeyPair: function () {
              var o = jc('ecGen', {});
              var priv = { _priv: o.priv, getParams: function () { return new JECParameterSpec(); } };
              var pub = {
                getW: function () {
                  return {
                    getAffineX: function () { return new JBigInteger(1, o.pubX); },
                    getAffineY: function () { return new JBigInteger(1, o.pubY); }
                  };
                }
              };
              return { getPrivate: function () { return priv; }, getPublic: function () { return pub; } };
            }
          };
        }
      },
      KeyFactory: {
        getInstance: function (alg) {
          var a = String(alg || '');
          if (a !== 'EC' && a !== 'RSA') throw new Error('unsupported KeyFactory');
          return {
            getParameterSpec: function (clazz) { return new JECParameterSpec(); },
            generatePublic: function (spec) {
              if (a === 'RSA') {
                var der = asBytes(spec && spec.der !== undefined ? spec.der : (spec && spec.__der));
                return { _rsaPub: der, _pubDer: bytesHex(der), __pubDer: bytesHex(der), __alg: a };
              }
              return { _ecPub: spec.point };
            }
          };
        }
      },
      spec: {
        ECGenParameterSpec: JECGenParameterSpec,
        ECParameterSpec: JECParameterSpec,
        ECPoint: JECPoint,
        ECPublicKeySpec: JECPublicKeySpec,
        X509EncodedKeySpec: function (der) { this.der = asBytes(der); this.__der = this.der; }
      }
    }
  };
  JInteger.TYPE = '__hiker_int__';
  var Q = {
    crypto: {
      DECRYPT_MODE: 2,
      ENCRYPT_MODE: 1,
      Mac: {
        getInstance: function (alg) {
          var a = String(alg || '');
          var key = null;
          return {
            init: function (ks) { key = ks && ks._key ? ks._key : []; },
            doFinal: function (msg) { return jc('hmac', { alg: a, key: key, msg: asBytes(msg) }); }
          };
        }
      },
      KeyAgreement: {
        getInstance: function (alg) {
          if (String(alg) !== 'ECDH') throw new Error('unsupported KeyAgreement');
          var priv = null, pub = null;
          return {
            init: function (k) { priv = k && k._priv; },
            doPhase: function (k) { pub = k && k._ecPub; return pub; },
            generateSecret: function () {
              if (!priv || !pub) throw new Error('ECDH 参数不完整');
              return jc('ecdh', { priv: priv, xHex: pub._xHex, yHex: pub._yHex });
            }
          };
        }
      },
      Cipher: {
        DECRYPT_MODE: 2,
        ENCRYPT_MODE: 1,
        getInstance: function (alg) {
          var a = String(alg || '');
          var h = Number(jc('cipherNew', { alg: a })) || 0;
          var mode = 0, key = null, spec = null, inited = false;
          function keyArg() {
            if (key && key.__pubDer !== undefined) return { pubDerHex: key.__pubDer };
            if (key && key._pubDer !== undefined) return { pubDerHex: key._pubDer };
            if (key && key._rsaPub !== undefined) return { pub: asBytes(key._rsaPub) };
            var kb = null;
            if (key && key._key !== undefined) kb = key._key;
            else if (key && key.__secret !== undefined) kb = key.__secret;
            else if (key && key.length !== undefined) kb = key;
            if (kb === null) throw new Error('Cipher 密钥未设置');
            var kh = hidOf(kb);
            if (kh) return { keyHid: kh };
            return { key: asBytes(kb) };
          }
          function specArgs() {
            var out = {};
            if (!spec) return out;
            var iv = spec.__iv !== undefined ? spec.__iv : spec.iv;
            if (iv !== undefined && iv !== null) {
              var ih = hidOf(iv);
              if (ih) out.ivHid = ih; else out.iv = asBytes(iv);
            }
            var tl = spec.__tagLen !== undefined ? spec.__tagLen : spec.tagLen;
            if (tl !== undefined && tl !== null) out.tagLen = Number(tl);
            return out;
          }
          function doInit() {
            var p = keyArg();
            p.h = h;
            p.mode = mode;
            var sa = specArgs();
            for (var k in sa) if (Object.prototype.hasOwnProperty.call(sa, k)) p[k] = sa[k];
            jc('cipherInit', p);
            inited = true;
          }
          return {
            init: function (m, ks, sp) {
              mode = Number(m);
              key = ks;
              spec = sp === undefined ? null : sp;
              doInit();
            },
            update: function () {
              if (!inited) doInit();
              if (arguments.length >= 5) {
                var ih = hidOf(arguments[0]), oh = hidOf(arguments[3]);
                if (ih && oh) {
                  return Number(jc('cipherUpdate5', {
                    h: h, inHid: ih, inOff: Number(arguments[1]), len: Number(arguments[2]),
                    outHid: oh, outOff: Number(arguments[4])
                  }));
                }
                var src0 = asBytes(arguments[0]), o0 = Number(arguments[1]), l0 = Number(arguments[2]);
                var res0 = jc('cipherFinal', { h: h, data: src0.slice(o0, o0 + l0) });
                for (var q = 0; q < res0.length; q++) arguments[3][Number(arguments[4]) + q] = res0[q];
                return res0.length;
              }
              if (arguments.length === 1) {
                var ah = hidOf(arguments[0]);
                return ah ? jc('cipherFinal', { h: h, data: [], hid: ah }) : jc('cipherFinal', { h: h, data: asBytes(arguments[0]) });
              }
              return null;
            },
            doFinal: function () {
              if (!inited) doInit();
              if (arguments.length >= 5) {
                var ih = hidOf(arguments[0]), oh = hidOf(arguments[3]);
                if (ih && oh) {
                  return Number(jc('cipherFinal5', {
                    h: h, inHid: ih, inOff: Number(arguments[1]), len: Number(arguments[2]),
                    outHid: oh, outOff: Number(arguments[4])
                  }));
                }
                var src0 = asBytes(arguments[0]), o0 = Number(arguments[1]), l0 = Number(arguments[2]);
                var res0 = jc('cipherFinal', { h: h, data: src0.slice(o0, o0 + l0) });
                for (var q = 0; q < res0.length; q++) arguments[3][Number(arguments[4]) + q] = res0[q];
                return res0.length;
              }
              var data = arguments.length >= 1 ? arguments[0] : [];
              var dh = hidOf(data);
              if (dh) return jc('cipherFinal', { h: h, data: [], hid: dh });
              if (data && data._b !== undefined) return jc('cipherFinal', { h: h, data: asBytes(data._b) });
              return jc('cipherFinal', { h: h, data: asBytes(data) });
            }
          };
        }
      },
      spec: {
        SecretKeySpec: JSecretKeySpec,
        GCMParameterSpec: JGCMParameterSpec,
        IvParameterSpec: JIvParameterSpec
      }
    }
  };
  var A = {
    util: { Base64: JBase64 },
    os: { Build: { VERSION: { SDK_INT: 34 }, VERSION_CODES: { LOLLIPOP: 21, M: 23, N: 24, O: 26, P: 28, Q: 29, R: 30 } } }
  };
  return { java: J, javax: Q, android: A };
  }
  this.__hikerJavaCompat = __hikerJavaCompat;
  this.__hikerJC = __hikerJavaCompat();
})();
