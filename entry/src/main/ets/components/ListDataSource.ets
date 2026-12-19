/**
 * 通用 LazyForEach 数据源（VodItem / 状态列表对象）。
 * 目的：大列表不再用 ForEach 一次性创建全部节点，改用增量刷新。
 * getData 越界返回可构造兜底对象，避免数据收缩那一帧框架按旧索引取值崩溃。
 */
import { VodItem } from '../model/Movie';

const EMPTY_VOD: VodItem = {
  id: '', tid: 0, name: '', type: '', pic: '', lang: '', area: '', year: 0,
  state: '', note: '', actor: '', director: '', des: '', sourceKey: '',
  tag: '', action: '', last: ''
};

export class VodItemDataSource implements IDataSource {
  private items: VodItem[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number { return this.items.length; }
  getData(index: number): VodItem {
    return index >= 0 && index < this.items.length ? this.items[index] : EMPTY_VOD;
  }
  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) this.listeners.push(listener);
  }
  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx: number = this.listeners.indexOf(listener);
    if (idx >= 0) this.listeners.splice(idx, 1);
  }
  setData(items: VodItem[]): void {
    this.items = items;
    for (const listener of this.listeners) listener.onDataReloaded();
  }
}

export class ObjectDataSource implements IDataSource {
  private items: Object[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number { return this.items.length; }
  getData(index: number): Object {
    return index >= 0 && index < this.items.length ? this.items[index] : new Object();
  }
  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) this.listeners.push(listener);
  }
  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx: number = this.listeners.indexOf(listener);
    if (idx >= 0) this.listeners.splice(idx, 1);
  }
  setData(items: Object[]): void {
    this.items = items;
    for (const listener of this.listeners) listener.onDataReloaded();
  }

  /** 单行状态更新：只通知该行，不再整表 reload */
  update(index: number, item: Object): void {
    if (index < 0 || index >= this.items.length) return;
    this.items[index] = item;
    for (const listener of this.listeners) listener.onDataChange(index);
  }
}

/** 泛型 LazyForEach 数据源：按类型提供越界兜底工厂，所有条目变化用 setData 整体通知。 */
export class ArrayDataSource<T> implements IDataSource {
  private items: T[] = [];
  private listeners: DataChangeListener[] = [];
  private fallback: () => T;

  constructor(fallback: () => T) {
    this.fallback = fallback;
  }

  totalCount(): number { return this.items.length; }
  getData(index: number): T {
    return index >= 0 && index < this.items.length ? this.items[index] : this.fallback();
  }
  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) this.listeners.push(listener);
  }
  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx: number = this.listeners.indexOf(listener);
    if (idx >= 0) this.listeners.splice(idx, 1);
  }
  setData(items: T[]): void {
    this.items = items;
    for (const listener of this.listeners) listener.onDataReloaded();
  }
  update(index: number, item: T): void {
    if (index < 0 || index >= this.items.length) return;
    this.items[index] = item;
    for (const listener of this.listeners) listener.onDataChange(index);
  }
}
