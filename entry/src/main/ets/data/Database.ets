/**
 * 数据库层 - 基于 @ohos.data.relationalStore
 * 
 * 历史记录、收藏管理
 */
import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { getInjectedContext } from '../utils/PreferencesUtil';

const DB_NAME = 'weiyingshi.db';

const SQL_CREATE_HISTORY = `CREATE TABLE IF NOT EXISTS history (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  vodId TEXT NOT NULL,
  sourceKey TEXT NOT NULL,
  name TEXT,
  pic TEXT,
  epName TEXT,
  epIndex INTEGER DEFAULT 0,
  flag TEXT,
  updateTime INTEGER,
  duration INTEGER DEFAULT 0,
  position INTEGER DEFAULT 0,
  watchedEps TEXT DEFAULT '',
  epProgress TEXT DEFAULT '',
  epUrl TEXT DEFAULT '',
  episodes TEXT DEFAULT '',
  playerEngine TEXT DEFAULT '',
  UNIQUE(vodId, sourceKey)
)`;

// 老库缺失字段时自动追加
const SQL_MIGRATE_HISTORY_WATCHED = `ALTER TABLE history ADD COLUMN watchedEps TEXT DEFAULT ''`;
const SQL_MIGRATE_HISTORY_EPPROG = `ALTER TABLE history ADD COLUMN epProgress TEXT DEFAULT ''`;
const SQL_MIGRATE_HISTORY_EPURL = `ALTER TABLE history ADD COLUMN epUrl TEXT DEFAULT ''`;
const SQL_MIGRATE_HISTORY_EPISODES = `ALTER TABLE history ADD COLUMN episodes TEXT DEFAULT ''`;
const SQL_MIGRATE_HISTORY_ENGINE = `ALTER TABLE history ADD COLUMN playerEngine TEXT DEFAULT ''`;

const SQL_CREATE_COLLECT = `CREATE TABLE IF NOT EXISTS collect (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  vodId TEXT NOT NULL,
  sourceKey TEXT NOT NULL,
  name TEXT,
  pic TEXT,
  updateTime INTEGER,
  UNIQUE(vodId, sourceKey)
)`;

let rdbStorePromise: Promise<relationalStore.RdbStore> | null = null;

/** single-flight：并发调用共享同一次 getRdbStore 与建表/迁移，失败时重置以便重试 */
async function getStore(): Promise<relationalStore.RdbStore> {
  if (rdbStorePromise === null) {
    rdbStorePromise = openAndMigrateStore();
  }
  try {
    return await rdbStorePromise;
  } catch (e) {
    rdbStorePromise = null;
    throw e instanceof Error ? e : new Error(String(e));
  }
}

async function openAndMigrateStore(): Promise<relationalStore.RdbStore> {
  let context: common.UIAbilityContext | null = getInjectedContext();
  if (context === null) {
    context = getContext() as common.UIAbilityContext;
  }
  const config: relationalStore.StoreConfig = {
    name: DB_NAME,
    securityLevel: relationalStore.SecurityLevel.S1
  };
  const store: relationalStore.RdbStore = await relationalStore.getRdbStore(context, config);
  await store.execute(SQL_CREATE_HISTORY);
  await store.execute(SQL_CREATE_COLLECT);
  const migrations: Array<Array<string>> = [
    [SQL_MIGRATE_HISTORY_WATCHED, 'watchedEps'],
    [SQL_MIGRATE_HISTORY_EPPROG, 'epProgress'],
    [SQL_MIGRATE_HISTORY_EPURL, 'epUrl'],
    [SQL_MIGRATE_HISTORY_EPISODES, 'episodes'],
    [SQL_MIGRATE_HISTORY_ENGINE, 'playerEngine']
  ];
  for (const item of migrations) {
    try {
      await store.execute(item[0]);
    } catch (e) {
      // 字段已存在时 SQLite 会报 duplicate column，属正常迁移幂等场景；其他异常留痕便于排查
      hilog.warn(0x0001, 'Database', 'migrate %{public}s ignored: %{public}s', item[1], String(e));
    }
  }
  return store;
}

export interface HistoryRecord {
  id?: number;
  vodId: string;
  sourceKey: string;
  name: string;
  pic: string;
  epName: string;
  epIndex: number;
  flag: string;
  updateTime: number;
  duration: number;
  position: number;
  watchedEps?: string;
  epProgress?: string;
  epUrl?: string;
  episodes?: string;
  playerEngine?: string;
}

export interface CollectRecord {
  id?: number;
  vodId: string;
  sourceKey: string;
  name: string;
  pic: string;
  updateTime: number;
}

export class HistoryRepository {
  static async save(record: HistoryRecord): Promise<void> {
    const store = await getStore();
    const now = Date.now();
    let pic: string = record.pic;
    if (pic.length === 0) {
      const existing: HistoryRecord | null = await HistoryRepository.get(record.vodId, record.sourceKey);
      pic = existing !== null ? existing.pic : '';
    }
    const values: relationalStore.ValuesBucket = {
      vodId: record.vodId,
      sourceKey: record.sourceKey,
      name: record.name,
      pic: pic,
      epName: record.epName,
      epIndex: record.epIndex,
      flag: record.flag,
      updateTime: record.updateTime || now,
      duration: record.duration,
      position: record.position,
      watchedEps: record.watchedEps ?? '',
      epProgress: record.epProgress ?? '',
      epUrl: record.epUrl ?? '',
      episodes: record.episodes ?? '',
      playerEngine: record.playerEngine ?? ''
    };
    const predicates = new relationalStore.RdbPredicates('history');
    predicates.equalTo('vodId', record.vodId);
    predicates.equalTo('sourceKey', record.sourceKey);
    const rows = await store.update(values, predicates);
    if (rows === 0) {
      // update 返 0 再 insert 不是原子的：播放进度定时器和退出保存可能并发跑到这里，
      // 两边都读到 rows===0，第二次 insert 撞 UNIQUE(vodId, sourceKey) 抛异常，
      // 而这里没有 try-catch，异常直接把这次历史保存丢掉。
      try {
        await store.insert('history', values);
      } catch (_eIns) {
        // 撞唯一键说明另一路已经插好了，用 upsert 语义覆盖一次即可
        try { await store.update(values, predicates); } catch (_eUpd) {}
      }
    }
  }

  static async getAll(limit: number = 50): Promise<HistoryRecord[]> {
    const store = await getStore();
    const predicates = new relationalStore.RdbPredicates('history');
    predicates.orderByDesc('updateTime');
    predicates.limitAs(limit);
    const resultSet = await store.query(predicates, [
      'id', 'vodId', 'sourceKey', 'name', 'pic', 'epName', 'epIndex', 'flag', 'updateTime', 'duration', 'position', 'watchedEps', 'epProgress', 'epUrl', 'episodes', 'playerEngine'
    ]);
    const list: HistoryRecord[] = [];
    while (resultSet.goToNextRow()) {
      list.push({
        id: resultSet.getLong(resultSet.getColumnIndex('id')),
        vodId: resultSet.getString(resultSet.getColumnIndex('vodId')),
        sourceKey: resultSet.getString(resultSet.getColumnIndex('sourceKey')),
        name: resultSet.getString(resultSet.getColumnIndex('name')),
        pic: resultSet.getString(resultSet.getColumnIndex('pic')),
        epName: resultSet.getString(resultSet.getColumnIndex('epName')),
        epIndex: resultSet.getLong(resultSet.getColumnIndex('epIndex')),
        flag: resultSet.getString(resultSet.getColumnIndex('flag')),
        updateTime: resultSet.getLong(resultSet.getColumnIndex('updateTime')),
        duration: resultSet.getLong(resultSet.getColumnIndex('duration')),
        position: resultSet.getLong(resultSet.getColumnIndex('position')),
        watchedEps: resultSet.getString(resultSet.getColumnIndex('watchedEps')),
        epProgress: resultSet.getString(resultSet.getColumnIndex('epProgress')),
        epUrl: resultSet.getString(resultSet.getColumnIndex('epUrl')),
        episodes: resultSet.getString(resultSet.getColumnIndex('episodes')),
        playerEngine: resultSet.getString(resultSet.getColumnIndex('playerEngine'))
      });
    }
    resultSet.close();
    return list;
  }

  /** 备份用：取全部历史记录（不受默认分页上限影响） */
  static async getAllForBackup(): Promise<HistoryRecord[]> {
    // 一百万条远超实际使用量，避免改动现有 getAll 的默认 50 条语义
    return await HistoryRepository.getAll(1000000);
  }

  /** 还原用：用备份记录整表替换历史 */
  static async replaceAll(records: HistoryRecord[]): Promise<void> {
    await HistoryRepository.clearAll();
    for (const record of records) {
      await HistoryRepository.save(record);
    }
  }

  /** 按剧名找最近一次播放记录（跨源/跨线路也命中） */
  static async getLatestByName(name: string): Promise<HistoryRecord | null> {
    const clean: string = name.trim();
    if (clean.length === 0) return null;
    const store = await getStore();
    const predicates = new relationalStore.RdbPredicates('history');
    predicates.equalTo('name', clean);
    predicates.orderByDesc('updateTime');
    predicates.limitAs(1);
    const resultSet = await store.query(predicates, [
      'id', 'vodId', 'sourceKey', 'name', 'pic', 'epName', 'epIndex', 'flag', 'updateTime', 'duration', 'position', 'watchedEps', 'epProgress', 'epUrl', 'episodes', 'playerEngine'
    ]);
    let record: HistoryRecord | null = null;
    if (resultSet.goToNextRow()) {
      record = {
        id: resultSet.getLong(resultSet.getColumnIndex('id')),
        vodId: resultSet.getString(resultSet.getColumnIndex('vodId')),
        sourceKey: resultSet.getString(resultSet.getColumnIndex('sourceKey')),
        name: resultSet.getString(resultSet.getColumnIndex('name')),
        pic: resultSet.getString(resultSet.getColumnIndex('pic')),
        epName: resultSet.getString(resultSet.getColumnIndex('epName')),
        epIndex: resultSet.getLong(resultSet.getColumnIndex('epIndex')),
        flag: resultSet.getString(resultSet.getColumnIndex('flag')),
        updateTime: resultSet.getLong(resultSet.getColumnIndex('updateTime')),
        duration: resultSet.getLong(resultSet.getColumnIndex('duration')),
        position: resultSet.getLong(resultSet.getColumnIndex('position')),
        watchedEps: resultSet.getString(resultSet.getColumnIndex('watchedEps')),
        epProgress: resultSet.getString(resultSet.getColumnIndex('epProgress')),
        epUrl: resultSet.getString(resultSet.getColumnIndex('epUrl')),
        episodes: resultSet.getString(resultSet.getColumnIndex('episodes')),
        playerEngine: resultSet.getString(resultSet.getColumnIndex('playerEngine'))
      };
    }
    resultSet.close();
    return record;
  }

  static async get(vodId: string, sourceKey: string): Promise<HistoryRecord | null> {
    const store = await getStore();
    const predicates = new relationalStore.RdbPredicates('history');
    predicates.equalTo('vodId', vodId);
    predicates.equalTo('sourceKey', sourceKey);
    const resultSet = await store.query(predicates, [
      'id', 'vodId', 'sourceKey', 'name', 'pic', 'epName', 'epIndex', 'flag', 'updateTime', 'duration', 'position', 'watchedEps', 'epProgress', 'epUrl', 'episodes', 'playerEngine'
    ]);
    let record: HistoryRecord | null = null;
    if (resultSet.goToNextRow()) {
      record = {
        id: resultSet.getLong(resultSet.getColumnIndex('id')),
        vodId: resultSet.getString(resultSet.getColumnIndex('vodId')),
        sourceKey: resultSet.getString(resultSet.getColumnIndex('sourceKey')),
        name: resultSet.getString(resultSet.getColumnIndex('name')),
        pic: resultSet.getString(resultSet.getColumnIndex('pic')),
        epName: resultSet.getString(resultSet.getColumnIndex('epName')),
        epIndex: resultSet.getLong(resultSet.getColumnIndex('epIndex')),
        flag: resultSet.getString(resultSet.getColumnIndex('flag')),
        updateTime: resultSet.getLong(resultSet.getColumnIndex('updateTime')),
        duration: resultSet.getLong(resultSet.getColumnIndex('duration')),
        position: resultSet.getLong(resultSet.getColumnIndex('position')),
        watchedEps: resultSet.getString(resultSet.getColumnIndex('watchedEps')),
        epProgress: resultSet.getString(resultSet.getColumnIndex('epProgress')),
        epUrl: resultSet.getString(resultSet.getColumnIndex('epUrl')),
        episodes: resultSet.getString(resultSet.getColumnIndex('episodes')),
        playerEngine: resultSet.getString(resultSet.getColumnIndex('playerEngine'))
      };
    }
    resultSet.close();
    return record;
  }

  static async updatePic(vodId: string, sourceKey: string, pic: string): Promise<void> {
    if (pic.length === 0) return;
    const store = await getStore();
    const values: relationalStore.ValuesBucket = { pic: pic };
    const predicates = new relationalStore.RdbPredicates('history');
    predicates.equalTo('vodId', vodId);
    predicates.equalTo('sourceKey', sourceKey);
    await store.update(values, predicates);
  }

  static async delete(vodId: string, sourceKey: string): Promise<void> {
    const store = await getStore();
    const predicates = new relationalStore.RdbPredicates('history');
    predicates.equalTo('vodId', vodId);
    predicates.equalTo('sourceKey', sourceKey);
    await store.delete(predicates);
  }

  static async clearAll(): Promise<void> {
    const store = await getStore();
    await store.delete(new relationalStore.RdbPredicates('history'));
  }

  static async updateProgress(vodId: string, sourceKey: string, position: number, duration: number): Promise<void> {
    const store = await getStore();
    const values: relationalStore.ValuesBucket = {
      position: position,
      duration: duration,
      updateTime: Date.now()
    };
    const predicates = new relationalStore.RdbPredicates('history');
    predicates.equalTo('vodId', vodId);
    predicates.equalTo('sourceKey', sourceKey);
    await store.update(values, predicates);
  }
}

export class CollectRepository {
  static async add(record: CollectRecord): Promise<void> {
    const store = await getStore();
    let pic: string = record.pic;
    if (pic.length === 0) {
      const existing: CollectRecord | null = await CollectRepository.get(record.vodId, record.sourceKey);
      pic = existing !== null ? existing.pic : '';
    }
    const values: relationalStore.ValuesBucket = {
      vodId: record.vodId,
      sourceKey: record.sourceKey,
      name: record.name,
      pic: pic,
      updateTime: record.updateTime || Date.now()
    };
    const predicates = new relationalStore.RdbPredicates('collect');
    predicates.equalTo('vodId', record.vodId);
    predicates.equalTo('sourceKey', record.sourceKey);
    const rows = await store.update(values, predicates);
    if (rows === 0) {
      // 并发收藏同源时第二路会撞 UNIQUE(vodId,sourceKey)，照 HistoryRepository.save 兜底
      try {
        await store.insert('collect', values);
      } catch (_eIns) {
        try { await store.update(values, predicates); } catch (_eUpd) {}
      }
    }
  }

  static async remove(vodId: string, sourceKey: string): Promise<void> {
    const store = await getStore();
    const predicates = new relationalStore.RdbPredicates('collect');
    predicates.equalTo('vodId', vodId);
    predicates.equalTo('sourceKey', sourceKey);
    await store.delete(predicates);
  }

  static async getAll(): Promise<CollectRecord[]> {
    const store = await getStore();
    const predicates = new relationalStore.RdbPredicates('collect');
    predicates.orderByDesc('updateTime');
    const resultSet = await store.query(predicates, ['id', 'vodId', 'sourceKey', 'name', 'pic', 'updateTime']);
    const list: CollectRecord[] = [];
    while (resultSet.goToNextRow()) {
      list.push({
        id: resultSet.getLong(resultSet.getColumnIndex('id')),
        vodId: resultSet.getString(resultSet.getColumnIndex('vodId')),
        sourceKey: resultSet.getString(resultSet.getColumnIndex('sourceKey')),
        name: resultSet.getString(resultSet.getColumnIndex('name')),
        pic: resultSet.getString(resultSet.getColumnIndex('pic')),
        updateTime: resultSet.getLong(resultSet.getColumnIndex('updateTime'))
      });
    }
    resultSet.close();
    return list;
  }

  /** 备份用：取全部收藏记录（getAll 本身已无上限） */
  static async getAllForBackup(): Promise<CollectRecord[]> {
    return await CollectRepository.getAll();
  }

  /** 还原用：用备份记录整表替换收藏 */
  static async replaceAll(records: CollectRecord[]): Promise<void> {
    await CollectRepository.clearAll();
    for (const record of records) {
      await CollectRepository.add(record);
    }
  }

  static async get(vodId: string, sourceKey: string): Promise<CollectRecord | null> {
    const store = await getStore();
    const predicates = new relationalStore.RdbPredicates('collect');
    predicates.equalTo('vodId', vodId);
    predicates.equalTo('sourceKey', sourceKey);
    const resultSet = await store.query(predicates, ['id', 'vodId', 'sourceKey', 'name', 'pic', 'updateTime']);
    let record: CollectRecord | null = null;
    if (resultSet.goToNextRow()) {
      record = {
        id: resultSet.getLong(resultSet.getColumnIndex('id')),
        vodId: resultSet.getString(resultSet.getColumnIndex('vodId')),
        sourceKey: resultSet.getString(resultSet.getColumnIndex('sourceKey')),
        name: resultSet.getString(resultSet.getColumnIndex('name')),
        pic: resultSet.getString(resultSet.getColumnIndex('pic')),
        updateTime: resultSet.getLong(resultSet.getColumnIndex('updateTime'))
      };
    }
    resultSet.close();
    return record;
  }

  static async updatePic(vodId: string, sourceKey: string, pic: string): Promise<void> {
    if (pic.length === 0) return;
    const store = await getStore();
    const values: relationalStore.ValuesBucket = { pic: pic };
    const predicates = new relationalStore.RdbPredicates('collect');
    predicates.equalTo('vodId', vodId);
    predicates.equalTo('sourceKey', sourceKey);
    await store.update(values, predicates);
  }

  static async has(vodId: string, sourceKey: string): Promise<boolean> {
    const store = await getStore();
    const predicates = new relationalStore.RdbPredicates('collect');
    predicates.equalTo('vodId', vodId);
    predicates.equalTo('sourceKey', sourceKey);
    const resultSet = await store.query(predicates, ['id']);
    const has = resultSet.goToNextRow();
    resultSet.close();
    return has;
  }

  static async clearAll(): Promise<void> {
    const store = await getStore();
    await store.delete(new relationalStore.RdbPredicates('collect'));
  }
}