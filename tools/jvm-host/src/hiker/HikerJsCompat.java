package hiker;

import java.util.ArrayDeque;
import java.util.Deque;
import java.util.HashSet;
import java.util.Set;

/**
 * C12: Rhino 1.7.13 ES6 语法兼容预处理。
 *
 * HikerView 内置 Rhino 1.7.13（Android 兼容版）不支持以下常见规则写法：
 * - 对象字面量属性简写：{wd:key, page, page_size:"20"} -> invalid object initializer
 * - 模板字符串插值：`hi ${name}` -> 被当成普通字符串，丢失插值
 *
 * 本类以词法扫描（跳过字符串、注释、正则）方式做等价改写，并将直接 eval(S) 改写为
 * RAW_MARK eval(__hiker('compat', String(S)))，使动态源码（混淆 eval 解码结果）先经
 * compat API 预处理，再由原作用域的直接 eval 执行，保留局部变量与全局 var 语义。
 */
public final class HikerJsCompat {
    private static final Set<String> KEYWORDS = new HashSet<String>();
    private static final Set<String> OBJ_START = new HashSet<String>();
    private static final Set<String> BLOCK_START = new HashSet<String>();

    static {
        String[] kw = {
            "true", "false", "null", "undefined", "function", "return", "var", "let", "const",
            "if", "else", "for", "while", "do", "switch", "case", "default", "break", "continue",
            "new", "delete", "typeof", "void", "in", "of", "instanceof", "try", "catch", "finally",
            "throw", "class", "extends", "import", "export", "with", "debugger", "async", "await",
            "yield", "get", "set"
        };
        for (String s : kw) KEYWORDS.add(s);
        String[] obj = {
            "=", "(", "[", ",", ":", "?", "=>", "&&", "||", "==", "!=", "===", "!==",
            "<", ">", "<=", ">=", "+", "-", "*", "/", "%", "!", "&", "|", "^", "~",
            "return", "throw", "case", "in", "of", "yield", "await", "void", "typeof", "delete"
        };
        for (String s : obj) OBJ_START.add(s);
        String[] block = { ")", "}", ";", "else", "try", "finally", "do", "switch" };
        for (String s : block) BLOCK_START.add(s);
    }

    private HikerJsCompat() {
    }

    /** 将顶层 java./javax./android. 成员访问重定向到受限兼容层对象，保持全局 java/javax 不可见（D3） */
    public static String rewriteJavaNames(String js) {
        if (js == null || js.isEmpty()) return js == null ? "" : js;
        StringBuilder out = new StringBuilder(js.length() + 128);
        int n = js.length();
        int i = 0;
        boolean inS = false, inD = false, inTpl = false, inLine = false, inBlock = false;
        int tplExprDepth = 0;
        while (i < n) {
            char c = js.charAt(i);
            if (inLine) {
                out.append(c);
                if (c == '\n') inLine = false;
                i++;
                continue;
            }
            if (inBlock) {
                out.append(c);
                if (c == '*' && i + 1 < n && js.charAt(i + 1) == '/') {
                    out.append('/');
                    i += 2;
                    inBlock = false;
                } else {
                    i++;
                }
                continue;
            }
            if (inTpl) {
                // 模板字面量文本不重写；${...} 插值表达式回到普通扫描，保持 java.* 受控重定向
                if (c == '\\' && i + 1 < n) {
                    out.append(c).append(js.charAt(i + 1));
                    i += 2;
                    continue;
                }
                if (c == '`') {
                    out.append(c);
                    inTpl = false;
                    i++;
                    continue;
                }
                if (c == '$' && i + 1 < n && js.charAt(i + 1) == '{') {
                    out.append("${");
                    inTpl = false;
                    tplExprDepth = 1;
                    i += 2;
                    continue;
                }
                out.append(c);
                i++;
                continue;
            }
            if (inS || inD) {
                out.append(c);
                if (c == '\\' && i + 1 < n) {
                    out.append(js.charAt(i + 1));
                    i += 2;
                    continue;
                }
                if ((inS && c == '\'') || (inD && c == '"')) { inS = false; inD = false; }
                i++;
                continue;
            }
            if (c == '/' && i + 1 < n && js.charAt(i + 1) == '/') {
                out.append("//"); i += 2; inLine = true; continue;
            }
            if (c == '/' && i + 1 < n && js.charAt(i + 1) == '*') {
                out.append("/*"); i += 2; inBlock = true; continue;
            }
            if (c == '\'') { out.append(c); inS = true; i++; continue; }
            if (c == '"') { out.append(c); inD = true; i++; continue; }
            if (c == '`') { out.append(c); inTpl = true; i++; continue; }
            char prev = out.length() > 0 ? out.charAt(out.length() - 1) : 0;
            boolean replaced = false;
            if (!isIdentChar(prev) && prev != '.') {
                // Packages.java.* / Packages.javax.* / Packages.android.* → 受控外观（__hikerJC）
                for (String pkg : new String[] { "java", "javax", "android" }) {
                    String full = "Packages." + pkg + ".";
                    if (js.startsWith(full, i)) {
                        out.append("__hikerJC.").append(pkg).append('.');
                        i += full.length();
                        replaced = true;
                        break;
                    }
                }
            }
            if (!replaced && !isIdentChar(prev) && prev != '.') {
                String[] ns = { "javax", "java", "android" };
                for (String nm : ns) {
                    if (js.startsWith(nm + ".", i)) {
                        out.append("__hikerJC.").append(nm).append('.');
                        i += nm.length() + 1;
                        replaced = true;
                        break;
                    }
                }
            }
            if (!replaced) { out.append(c); i++; }
            if (tplExprDepth > 0) {
                if (c == '{') tplExprDepth++;
                else if (c == '}') {
                    tplExprDepth--;
                    if (tplExprDepth == 0) inTpl = true;
                }
            }
        }
        return out.toString();
    }

    private static boolean isIdentChar(char c) {
        return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
            || c == '_' || c == '$';
    }

    public static String transform(String js) {
        if (js == null || js.isEmpty()) return js == null ? "" : js;
        // Rhino 1.7.13 不支持 for-of：先做下标循环改写，再做模板串/简写/eval 处理
        if (js.indexOf("for") >= 0 && js.indexOf("of") >= 0) js = rewriteForOf(js);
        if (js.indexOf('`') < 0 && js.indexOf("eval") < 0 && js.indexOf("catch") < 0
            && !looksLikeShorthand(js)) return js;
        Scanner sc = new Scanner(js);
        StringBuilder out = new StringBuilder(js.length() + 64);
        Deque<Boolean> objStack = new ArrayDeque<Boolean>();
        String prev = "";
        boolean rawEval = false;
        boolean inObjValue = false;
        boolean pendingEval = false;
        int parenDepth = 0;
        int catchSeq = 0;
        while (!sc.eof()) {
            char c = sc.peek();
            if (c == '\'' || c == '"') {
                String lit = sc.readString();
                out.append(lit);
                prev = "STR";
                rawEval = false;
                inObjValue = false;
                continue;
            }
            if (c == '/' && sc.peek(1) == '/') {
                out.append(sc.readLineComment());
                prev = "COMMENT";
                continue;
            }
            if (c == '/' && sc.peek(1) == '*') {
                String comment = sc.readBlockComment();
                out.append(comment);
                if (comment.contains("/*RAW*/")) rawEval = true;
                prev = "COMMENT";
                continue;
            }
            if (c == '`') {
                out.append(sc.readTemplate());
                prev = "STR";
                rawEval = false;
                inObjValue = false;
                continue;
            }
            if (c == '/' && isRegexStart(prev)) {
                out.append(sc.readRegex());
                prev = "REGEX";
                rawEval = false;
                inObjValue = false;
                continue;
            }
            if (isIdentStart(c)) {
                String id = sc.readIdent();
                String next = sc.peekSignificant();
                boolean isObjKey = inObjValue && Boolean.TRUE.equals(objStack.peek())
                    && !KEYWORDS.contains(id) && (",".equals(next) || "}".equals(next));
                boolean isDirectEval = "eval".equals(id) && "(".equals(next)
                    && !rawEval && !".".equals(prev) && !"function".equals(prev);
                boolean isOptionalCatch = "catch".equals(id) && "{".equals(next)
                    && !".".equals(prev);
                if (isDirectEval) {
                    out.append("/*RAW*/eval(__hiker('compat', String(");
                    pendingEval = true;
                } else if (isOptionalCatch) {
                    // Rhino 1.7.13 不支持 ES2019 catch {} 可选绑定；唯一名避免遮蔽外层变量
                    out.append("catch (__hikerCatch").append(catchSeq++).append(')');
                } else if (isObjKey) {
                    out.append(id).append(": ").append(id);
                } else {
                    out.append(id);
                }
                prev = id;
                rawEval = false;
                inObjValue = false;
                continue;
            }
            sc.advance();
            if (c == '{') {
                boolean isObj = OBJ_START.contains(prev)
                    || Boolean.TRUE.equals(objStack.peek()) && ("{".equals(prev) || ",".equals(prev) || ":".equals(prev));
                objStack.push(isObj);
                out.append('{');
                inObjValue = isObj;
            } else if (c == '}') {
                if (!objStack.isEmpty()) objStack.pop();
                out.append('}');
                inObjValue = false;
            } else if (c == ',') {
                out.append(',');
                inObjValue = Boolean.TRUE.equals(objStack.peek());
            } else if (c == ':' || c == '=' || c == '(' || c == '[' || c == '?' || c == ';' || c == ')' || c == ']') {
                if (c == '(' || c == '[') {
                    objStack.push(Boolean.FALSE);
                    if (c == '(') {
                        parenDepth++;
                        if (pendingEval) {
                            sc.evalClosures.push(parenDepth);
                            pendingEval = false;
                        }
                    }
                } else if (c == ')' || c == ']') {
                    if (!objStack.isEmpty()) objStack.pop();
                    if (c == ')') {
                        if (!sc.evalClosures.isEmpty() && sc.evalClosures.peek() == parenDepth) {
                            sc.appendEvalClosure(out);
                        }
                        parenDepth--;
                    }                }
                out.append(c);
                inObjValue = false;
            } else {
                out.append(c);
            }
            String token = String.valueOf(c);
            if (c == '=' && sc.peek() == '>') {
                sc.advance();
                out.append('>');
                token = "=>";
            } else if ((c == '=' || c == '!' || c == '<' || c == '>') && sc.peek() == '=') {
                sc.advance();
                out.append('=');
                token = c + "=";
                if (sc.peek() == '=') {
                    sc.advance();
                    out.append('=');
                    token += "=";
                }
            } else if ((c == '&' || c == '|') && sc.peek() == c) {
                sc.advance();
                out.append(c);
                token = String.valueOf(c) + c;
            }
            if (!Character.isWhitespace(c)) {
                prev = token;
            }
            rawEval = false;
        }
        if (!sc.evalClosures.isEmpty()) sc.appendEvalClosure(out);
        return out.toString();
    }

    private static boolean looksLikeShorthand(String js) {
        return js.indexOf('{') >= 0 && (js.indexOf(',') >= 0 || js.indexOf('}') >= 0);
    }

    /**
     * Rhino 1.7.13 不支持 for (x of iterable) / for (let [a, b] of iterable)，
     * 改写为等价下标循环：
     *   for (let __ofN = __hikerIter(expr), __oiN = 0, x;
     *        __oiN < __ofN.length && ((x = __ofN[__oiN]), true); __oiN++)
     * 仅处理简单标识符与扁平数组解构；其余复杂模式原样保留。
     */
    private static String rewriteForOf(String js) {
        StringBuilder out = new StringBuilder(js.length() + 64);
        int n = js.length();
        int i = 0;
        int seq = 0;
        char prev = '\0';
        while (i < n) {
            char c = js.charAt(i);
            if (c == '\'' || c == '"') {
                int start = i;
                i = skipQuoted(js, i);
                out.append(js, start, i);
                prev = '"';
                continue;
            }
            if (c == '`') {
                int start = i;
                i = skipTemplateLiteral(js, i);
                out.append(js, start, i);
                prev = '`';
                continue;
            }
            if (c == '/' && i + 1 < n && js.charAt(i + 1) == '/') {
                int start = i;
                while (i < n && js.charAt(i) != '\n') i++;
                out.append(js, start, i);
                continue;
            }
            if (c == '/' && i + 1 < n && js.charAt(i + 1) == '*') {
                int start = i;
                int e = js.indexOf("*/", i + 2);
                i = e < 0 ? n : e + 2;
                out.append(js, start, i);
                continue;
            }
            if (c == '/' && isRegexStart(String.valueOf(prev))) {
                int start = i;
                i = skipRegexLiteral(js, i);
                out.append(js, start, i);
                prev = '/';
                continue;
            }
            if (isIdentStart(c)) {
                int start = i;
                while (i < n && isIdentPart(js.charAt(i))) i++;
                String id = js.substring(start, i);
                if ("for".equals(id) && prev != '.') {
                    int j = i;
                    while (j < n && Character.isWhitespace(js.charAt(j))) j++;
                    if (j < n && js.charAt(j) == '(') {
                        int close = findMatchingParen(js, j);
                        if (close > j) {
                            String rewritten = rewriteForOfHeader(js.substring(j + 1, close), seq);
                            if (rewritten != null) {
                                out.append("for (").append(rewritten).append(')');
                                i = close + 1;
                                prev = ')';
                                seq++;
                                continue;
                            }
                        }
                    }
                }
                out.append(id);
                prev = id.charAt(id.length() - 1);
                continue;
            }
            out.append(c);
            if (!Character.isWhitespace(c)) prev = c;
            i++;
        }
        return out.toString();
    }

    private static String rewriteForOfHeader(String inner, int seq) {
        String s = inner == null ? "" : inner.trim();
        if (!s.startsWith("let ") && !s.startsWith("var ") && !s.startsWith("const ")) return null;
        int sp = s.indexOf(' ');
        String rest = s.substring(sp + 1).trim();
        int ofIdx = findOfKeyword(rest);
        if (ofIdx < 0) return null;
        String decl = rest.substring(0, ofIdx).trim();
        String expr = rest.substring(ofIdx + 2).trim();
        if (decl.isEmpty() || expr.isEmpty()) return null;
        String it = "__of" + seq, idx = "__oi" + seq, tmp = "__ot" + seq;
        if (decl.matches("[A-Za-z_$][A-Za-z0-9_$]*")) {
            return "let " + it + " = __hikerIter(" + expr + "), " + idx + " = 0, " + decl + "; "
                + idx + " < " + it + ".length && ((" + decl + " = " + it + "[" + idx + "]), true); "
                + idx + "++";
        }
        // 扁平数组解构：[a, b] / [a] / [, b]
        if (decl.startsWith("[") && decl.endsWith("]")) {
            String body = decl.substring(1, decl.length() - 1).trim();
            if (body.isEmpty()) return null;
            String[] parts = body.split(",", -1);
            StringBuilder assigns = new StringBuilder();
            StringBuilder names = new StringBuilder();
            for (int k = 0; k < parts.length; k++) {
                String p = parts[k].trim();
                if (p.isEmpty()) continue;
                if (!p.matches("[A-Za-z_$][A-Za-z0-9_$]*")) return null;
                if (names.length() > 0) names.append(", ");
                names.append(p);
                if (assigns.length() > 0) assigns.append(", ");
                assigns.append(p).append(" = ").append(tmp).append('[').append(k).append(']');
            }
            if (assigns.length() == 0) return null;
            return "let " + it + " = __hikerIter(" + expr + "), " + idx + " = 0, " + tmp + ", " + names + "; "
                + idx + " < " + it + ".length && ((" + tmp + " = " + it + "[" + idx + "]), (" + assigns + "), true); "
                + idx + "++";
        }
        return null;
    }

    /** 定位顶层空白分隔的 of 关键字，返回其起始下标；找不到返回 -1 */
    private static int findOfKeyword(String s) {
        int n = s.length();
        int depth = 0;
        for (int i = 0; i < n; i++) {
            char c = s.charAt(i);
            if (c == '\'' || c == '"') { i = skipQuoted(s, i) - 1; continue; }
            if (c == '(' || c == '[' || c == '{') { depth++; continue; }
            if (c == ')' || c == ']' || c == '}') { depth--; continue; }
            if (depth == 0 && c == 'o' && i + 1 < n && s.charAt(i + 1) == 'f') {
                boolean leftOk = i > 0 && Character.isWhitespace(s.charAt(i - 1));
                boolean rightOk = i + 2 < n && Character.isWhitespace(s.charAt(i + 2));
                if (leftOk && rightOk) return i;
            }
        }
        return -1;
    }

    private static int skipQuoted(String s, int i) {
        char q = s.charAt(i++);
        int n = s.length();
        while (i < n) {
            char c = s.charAt(i++);
            if (c == '\\' && i < n) i++;
            else if (c == q || c == '\n') break;
        }
        return i;
    }

    private static int skipTemplateLiteral(String s, int i) {
        int n = s.length();
        i++;
        while (i < n) {
            char c = s.charAt(i);
            if (c == '\\' && i + 1 < n) { i += 2; continue; }
            if (c == '`') return i + 1;
            if (c == '$' && i + 1 < n && s.charAt(i + 1) == '{') {
                i = skipTemplateExpr(s, i + 2);
                continue;
            }
            i++;
        }
        return i;
    }

    private static int skipTemplateExpr(String s, int i) {
        int n = s.length();
        int brace = 1;
        while (i < n && brace > 0) {
            char c = s.charAt(i);
            if (c == '\'' || c == '"') { i = skipQuoted(s, i); continue; }
            if (c == '`') { i = skipTemplateLiteral(s, i); continue; }
            if (c == '{') { brace++; i++; continue; }
            if (c == '}') { brace--; i++; continue; }
            i++;
        }
        return i;
    }

    private static int skipRegexLiteral(String s, int i) {
        int n = s.length();
        i++;
        boolean cls = false;
        while (i < n) {
            char c = s.charAt(i++);
            if (c == '\\' && i < n) i++;
            else if (c == '[') cls = true;
            else if (c == ']') cls = false;
            else if (c == '/' && !cls) break;
            else if (c == '\n') break;
        }
        while (i < n && Character.isLetter(s.charAt(i))) i++;
        return i;
    }

    private static int findMatchingParen(String s, int open) {
        int n = s.length();
        int depth = 0;
        int i = open;
        char prev = '(';
        while (i < n) {
            char c = s.charAt(i);
            if (c == '\'' || c == '"') { i = skipQuoted(s, i); prev = '"'; continue; }
            if (c == '`') { i = skipTemplateLiteral(s, i); prev = '`'; continue; }
            if (c == '/' && i + 1 < n && s.charAt(i + 1) == '/') { while (i < n && s.charAt(i) != '\n') i++; continue; }
            if (c == '/' && i + 1 < n && s.charAt(i + 1) == '*') {
                int e = s.indexOf("*/", i + 2);
                i = e < 0 ? n : e + 2;
                continue;
            }
            if (c == '/' && isRegexStart(String.valueOf(prev))) { i = skipRegexLiteral(s, i); prev = '/'; continue; }
            if (c == '(') { depth++; prev = '('; i++; continue; }
            if (c == ')') { depth--; if (depth == 0) return i; prev = ')'; i++; continue; }
            if (!Character.isWhitespace(c)) prev = c;
            i++;
        }
        return -1;
    }

    private static boolean isIdentStart(char c) {
        return Character.isLetter(c) || c == '_' || c == '$';
    }

    private static boolean isIdentPart(char c) {
        return isIdentStart(c) || Character.isDigit(c);
    }

    private static boolean isRegexStart(String prev) {
        if (prev.isEmpty()) return true;
        return OBJ_START.contains(prev) || "COMMENT".equals(prev) || ";".equals(prev)
            || "{".equals(prev) || "return".equals(prev);
    }

    /** 极简词法扫描器：保留原始字面量，识别模板串与 eval 括号配对 */
    private static final class Scanner {
        private final String s;
        private int pos;
        private final Deque<Integer> evalClosures = new ArrayDeque<Integer>();

        Scanner(String s) {
            this.s = s;
        }

        boolean eof() {
            return pos >= s.length();
        }

        char peek() {
            return pos < s.length() ? s.charAt(pos) : '\0';
        }

        char peek(int off) {
            return pos + off < s.length() ? s.charAt(pos + off) : '\0';
        }

        void advance() {
            if (pos < s.length()) pos++;
        }

        String readString() {
            int start = pos;
            char q = s.charAt(pos++);
            while (pos < s.length()) {
                char c = s.charAt(pos++);
                if (c == '\\' && pos < s.length()) {
                    pos++;
                } else if (c == q || c == '\n') {
                    break;
                }
            }
            return s.substring(start, pos);
        }

        String readLineComment() {
            int start = pos;
            while (pos < s.length() && s.charAt(pos) != '\n') pos++;
            return s.substring(start, pos);
        }

        String readBlockComment() {
            int start = pos;
            int end = s.indexOf("*/", pos + 2);
            pos = end < 0 ? s.length() : end + 2;
            return s.substring(start, pos);
        }

        String readRegex() {
            int start = pos;
            pos++; // '/'
            boolean cls = false;
            while (pos < s.length()) {
                char c = s.charAt(pos++);
                if (c == '\\' && pos < s.length()) {
                    pos++;
                } else if (c == '[') {
                    cls = true;
                } else if (c == ']') {
                    cls = false;
                } else if (c == '/' && !cls) {
                    break;
                } else if (c == '\n') {
                    break;
                }
            }
            while (pos < s.length() && Character.isLetter(s.charAt(pos))) pos++;
            return s.substring(start, pos);
        }

        String readIdent() {
            int start = pos;
            while (pos < s.length() && isIdentPart(s.charAt(pos))) pos++;
            return s.substring(start, pos);
        }

        /** 跳过空白与注释，返回下一个有效字符（用于判断简写/eval 调用） */
        String peekSignificant() {
            int p = pos;
            while (p < s.length()) {
                char c = s.charAt(p);
                if (Character.isWhitespace(c)) {
                    p++;
                } else if (c == '/' && p + 1 < s.length() && s.charAt(p + 1) == '/') {
                    p += 2;
                    while (p < s.length() && s.charAt(p) != '\n') p++;
                } else if (c == '/' && p + 1 < s.length() && s.charAt(p + 1) == '*') {
                    int e = s.indexOf("*/", p + 2);
                    p = e < 0 ? s.length() : e + 2;
                } else {
                    return String.valueOf(c);
                }
            }
            return "";
        }

        /** 把模板字符串转换为 "a" + (expr) + "b" 形式的字符串拼接 */
        String readTemplate() {
            pos++; // 起始反引号
            StringBuilder parts = new StringBuilder("\"\"");
            StringBuilder lit = new StringBuilder();
            while (pos < s.length()) {
                char c = s.charAt(pos);
                if (c == '`') {
                    pos++;
                    if (lit.length() > 0) appendPart(parts, lit.toString());
                    return parts.toString();
                }
                if (c == '$' && pos + 1 < s.length() && s.charAt(pos + 1) == '{') {
                    pos += 2;
                    if (lit.length() > 0) {
                        appendPart(parts, lit.toString());
                        lit.setLength(0);
                    }
                    StringBuilder expr = new StringBuilder();
                    readTemplateExpr(expr);
                    parts.append(" + (").append(transform(expr.toString())).append(")");
                    continue;
                }
                if (c == '\\' && pos + 1 < s.length()) {
                    pos++;
                    char e = s.charAt(pos++);
                    switch (e) {
                        case 'n': lit.append('\n'); break;
                        case 'r': lit.append('\r'); break;
                        case 't': lit.append('\t'); break;
                        case 'b': lit.append('\b'); break;
                        case 'f': lit.append('\f'); break;
                        case 'v': lit.append('\u000B'); break;
                        case '0': lit.append('\0'); break;
                        case 'u':
                            if (pos + 4 <= s.length()) {
                                try {
                                    lit.append((char) Integer.parseInt(s.substring(pos, pos + 4), 16));
                                    pos += 4;
                                } catch (NumberFormatException ignored) {
                                    lit.append('u');
                                }
                            }
                            break;
                        case 'x':
                            if (pos + 2 <= s.length()) {
                                try {
                                    lit.append((char) Integer.parseInt(s.substring(pos, pos + 2), 16));
                                    pos += 2;
                                } catch (NumberFormatException ignored) {
                                    lit.append('x');
                                }
                            }
                            break;
                        default: lit.append(e);
                    }
                } else {
                    lit.append(c);
                    pos++;
                }
            }
            if (lit.length() > 0) appendPart(parts, lit.toString());
            return parts.toString();
        }

        /** 扫描 ${...} 表达式，正确跳过字符串/嵌套模板/注释/正则，pos 停在 '}' 之后 */
        private void readTemplateExpr(StringBuilder expr) {
            int brace = 1;
            char lastSignificant = '\0';
            while (pos < s.length() && brace > 0) {
                char e = s.charAt(pos);
                if (e == '\'' || e == '"') {
                    int start = pos;
                    readString();
                    expr.append(s, start, pos);
                    lastSignificant = '"';
                } else if (e == '`') {
                    // 保留嵌套模板的转换结果，避免把反引号模板原样留给 Rhino 1.7.13
                    expr.append(readTemplate());
                    lastSignificant = '"';
                } else if (e == '/' && pos + 1 < s.length() && s.charAt(pos + 1) == '/') {
                    int start = pos;
                    readLineComment();
                    expr.append(s, start, pos);
                } else if (e == '/' && pos + 1 < s.length() && s.charAt(pos + 1) == '*') {
                    int start = pos;
                    readBlockComment();
                    expr.append(s, start, pos);
                } else if (e == '/' && canStartRegex(lastSignificant, expr)) {
                    int start = pos;
                    readRegex();
                    expr.append(s, start, pos);
                    lastSignificant = '/';
                } else if (e == '{') {
                    brace++;
                    expr.append(e);
                    lastSignificant = e;
                    pos++;
                } else if (e == '}') {
                    brace--;
                    pos++;
                    if (brace > 0) expr.append('}');
                    lastSignificant = '}';
                } else {
                    expr.append(e);
                    if (!Character.isWhitespace(e)) lastSignificant = e;
                    pos++;
                }
            }
        }

        private static boolean canStartRegex(char prev, StringBuilder expr) {
            if (prev == '\0') return true;
            if ("=(,:[!&|?{;+-*%^~<>".indexOf(prev) >= 0) return true;
            int len = expr.length();
            return len >= 6 && expr.substring(len - 6).equals("return");
        }

        private static void appendPart(StringBuilder parts, String lit) {
            parts.append(" + ").append(HikerJs.jsString(lit));
        }

        /** 在 eval(...) 的右括号前闭合 compat/String 调用 */
        void appendEvalClosure(StringBuilder out) {
            evalClosures.pop();
            out.append(")))");
        }
    }
}
