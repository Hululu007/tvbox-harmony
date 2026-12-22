# -*- coding: utf-8 -*-
"""内嵌 CPython 回归测试用 py 源（离线，返回固定 TVBox JSON）。"""
import json
from base.spider import Spider


class Spider(Spider):
    def getName(self):
        return "PyRuntimeTest"

    def init(self, extend=""):
        self.extend = extend
        self.tag = "py-ok"

    def homeContent(self, filter):
        return {
            "class": [{"type_id": "1", "type_name": "测试分类"}],
            "filters": {},
            "list": [{
                "vod_id": "vod_1",
                "vod_name": "Python 源测试视频",
                "vod_pic": "https://example.com/p.jpg",
                "vod_remarks": "CPython 3.12"
            }]
        }

    def homeVideoContent(self):
        return {"list": [{"vod_id": "vod_1", "vod_name": "首页推荐"}]}

    def categoryContent(self, tid, pg, filter, extend):
        return {"list": [{"vod_id": "vod_" + str(tid), "vod_name": "分类" + str(tid) + "_第" + str(pg) + "页"}],
                "pagecount": 1, "limit": 20, "total": 1, "page": int(pg)}

    def detailContent(self, ids):
        return {"list": [{"vod_id": ids[0] if ids else "", "vod_name": "详情测试",
                          "vod_play_from": "test$$$", "vod_play_url": "正片$https://example.com/a.m3u8$$$"}]}

    def searchContent(self, key, quick, pg="1"):
        return {"list": [{"vod_id": "s_1", "vod_name": "搜索:" + str(key) + "@" + str(pg)}],
                "pagecount": 1, "limit": 20, "total": 1, "page": 1}

    def playerContent(self, flag, id, vipFlags):
        return {"parse": 0, "jx": 0, "url": "https://example.com/a.m3u8", "header": {"User-Agent": "Mozilla/5.0"}}

    def isVideoFormat(self, url):
        return False

    def manualVideoCheck(self):
        return False

    def destroy(self):
        pass
