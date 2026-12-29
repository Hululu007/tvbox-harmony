// 搜索结果关联度离线单测：直接加载线上 ArkTS 源码（剥离类型标注后在 Node VM 中执行）
// 用法：node scripts/hiker-verify/search-relevance-test.mjs
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const src = fs.readFileSync(path.resolve(__dirname, '../../entry/src/main/ets/utils/SearchRelevance.ets'), 'utf8');

// 仅剥离本文件用到的 TS 类型标注，不改动算法逻辑
const js = src
  .replace(/^export /gm, '')
  .replace(/^(const|let) (\w+)\s*:\s*[^=]+=\s*/gm, '$1 $2 =')
  .replace(/^function (\w+)\(([\s\S]*?)\)\s*:\s*[^{]+\{/gm, (_m, name, params) =>
    'function ' + name + '(' + params.replace(/(\w+)\s*:\s*[A-Za-z0-9_<>\[\]|]+/g, '$1') + ') {')
  .replace(/\((\w+): (string|number|boolean)\)/g, '($1)')
  .replace(/\((\w+)\): (boolean|void|number|string) =>/g, '($1) =>')
  .replace(/(\w+): (string\[\]|number\[\]|string|number|Set<string>|boolean)/g, '$1')
  .replace(/new Set<string>\(\)/g, 'new Set()')
  .replace(/: void\b/g, '');

const sandbox = { Set, Math, RegExp, console };
vm.createContext(sandbox);
vm.runInContext(js + '\nthis.relevanceScore = relevanceScore; this.isRelevantResult = isRelevantResult;', sandbox);
const { relevanceScore, isRelevantResult } = sandbox;

const cases = [
  // 真机「庆余年」搜索实际样本：必须保留
  ['庆余年14.mp4', '庆余年', true],
  ['庆余年(第2季).Joy.of.Life.Season02.2024.WEB-DL.UHD-2160p.HEVC.2Audios.DDP2.0.BitRabbit', '庆余年', true],
  ['庆余年2019', '庆余年', true],
  ['🔍 庆余年', '庆余年', true],
  ['【庆余年】全集 1080P 蓝光', '庆余年', true],
  // 真机「庆余年」搜索实际样本：必须滤除
  ['(同城美女真实裸聊 yuu22.com)26 短发气质美少妇约跑友到酒店里面看着庆余年花样多样啪啪无套做爱，战后的逼逼湿漉漉的水很多', '庆余年', false],
  ['(同城美女真实裸聊 tuu68.com)23 短发气质美少妇约跑友到酒店里面看着庆余年花样多样啪啪无套做爱，战后的逼逼湿漉漉的水很多', '庆余年', false],
  ['Joy of Life S02E25 2024 1080p DSNP WEB-DL H264 AAC-ADWeb', '庆余年', false],
  ['全站最新电影资源每日更新 今日推荐 庆余年 第5部 高清下载', '庆余年', false],
  // 通用场景
  ['凡人修仙传 第100集 4K', '凡人修仙', true],
  ['美女与野兽 2017 1080P', '美女与野兽', true],
  ['庆余年 第二季 4K 全集', '庆余年 4K', true],
  ['Second Signal 2024 1080p', '第二个信号', false],
  ['第二个信号 第1集', '第二个信号', true],
  ['', '庆余年', false],
  ['庆余年', '', false],
];

let pass = 0;
for (const [title, kw, expected] of cases) {
  const score = relevanceScore(title, kw);
  const got = isRelevantResult(title, kw);
  const ok = got === expected;
  if (!ok) {
    console.error(`FAIL score=${score} expected=${expected} got=${got} kw="${kw}" title="${title.slice(0, 80)}"`);
    process.exitCode = 1;
  } else {
    pass++;
  }
}
console.log(`SearchRelevanceTest ${pass}/${cases.length} PASS`);
