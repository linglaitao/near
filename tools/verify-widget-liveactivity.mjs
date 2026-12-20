// 反向验证：路线图第④段「她能一直在」这一批 —— 桌面小组件 + 灵动岛/实时活动。
//
// 落的东西：
//   A. ios/Shared/NearActivityAttributes.swift —— App 与扩展共用的 ActivityAttributes
//   B. ios/NearWidget/ —— WidgetKit 扩展（NearWidgetBundle / NearStatusWidget / NearLiveActivityWidget）
//   C. ios/Near/NearLiveActivity.swift —— App 侧：写 App Group + Activity.request/update/end
//   D. AppStore.applyRunState 调 NearLiveActivity.shared.sync
//   E. project.yml：NearWidget 扩展 target + Near 的 target 依赖 + 两边都编 Shared
//   F. Near/Info.plist 的 NSSupportsLiveActivities
//
// 每一条都要「反向验证」：把关键实现改坏，断言必须红。
import { readFileSync, existsSync } from 'node:fs';

const read = (p) => (existsSync(p) ? readFileSync(p, 'utf8') : '');

const project = read('ios/project.yml');
const info = read('ios/Near/Info.plist');
const attrs = read('ios/Shared/NearActivityAttributes.swift');
const bundle = read('ios/NearWidget/NearWidgetBundle.swift');
const status = read('ios/NearWidget/NearStatusWidget.swift');
const live = read('ios/NearWidget/NearLiveActivityWidget.swift');
const appSide = read('ios/Near/NearLiveActivity.swift');
const appStore = read('ios/Near/AppStore.swift');
const widgetInfo = read('ios/NearWidget/Info.plist');

const rules = {
  widgetTarget: (s) => s.includes('NearWidget:') && s.includes('type: app-extension')
    && s.includes('PRODUCT_BUNDLE_IDENTIFIER: com.near.app.NearWidget')
    && s.includes('INFOPLIST_FILE: NearWidget/Info.plist')
    && s.includes('com.apple.widgetkit-extension'),
  widgetEmbedded: (s) => s.includes('- target: NearWidget')
    && s.includes('- path: Shared'),
  liveActivitiesKey: (s) => s.includes('NSSupportsLiveActivities'),
  attributesShared: (s) => s.includes('struct NearActivityAttributes: ActivityAttributes')
    && s.includes('struct ContentState: Codable, Hashable'),
  widgetBundle: (s) => s.includes('NearWidgetBundle: WidgetBundle')
    && s.includes('NearStatusWidget()') && s.includes('NearLiveActivityWidget()'),
  widgetTimeline: (s) => s.includes('TimelineProvider') && s.includes('StaticConfiguration')
    && s.includes('group.com.near.app.WQ'),
  widgetContainerBg: (s) => s.includes('containerBackground(for: .widget)'),
  liveActivityUI: (s) => s.includes('ActivityConfiguration(for: NearActivityAttributes.self)')
    && s.includes('dynamicIsland: {') && s.includes('DynamicIslandExpandedRegion')
    && s.includes('compactLeading'),
  appSideActivity: (s) => s.includes('Activity.request(') && s.includes('ActivityContent(state:')
    && s.includes('reloadTimelines(ofKind:')
    && s.includes('areActivitiesEnabled')
    && s.includes('containerURL(forSecurityApplicationGroupIdentifier:')
    && s.includes('Activity<NearActivityAttributes>.activities'),
  appSideSuite: (s) => s.includes('static let suite = "group.com.near.app.WQ"'),
  appStoreSync: (s) => s.includes('NearLiveActivity.shared.sync(key: ak, text: at, phase: ap, sessionId: asid, name: anm)')
    && s.includes('Task { @MainActor in') && s.includes('liveActivityLast'),
};

const cases = [
  {
    name: '① 现状',
    src: { project, info, attrs, bundle, status, live, appSide, appStore, widgetInfo },
    want: { widgetTarget: true, widgetEmbedded: true, liveActivitiesKey: true, attributesShared: true,
            widgetBundle: true, widgetTimeline: true, widgetContainerBg: true, liveActivityUI: true,
            appSideActivity: true, appSideSuite: true, appStoreSync: true },
  },
  {
    name: '② 删掉 NSSupportsLiveActivities（实时活动一申请就被拒）',
    src: { project, info: info.replace('NSSupportsLiveActivities', 'NSSupportLive'),
           attrs, bundle, status, live, appSide, appStore, widgetInfo },
    want: { liveActivitiesKey: false },
  },
  {
    name: '③ 主 target 没嵌 NearWidget 扩展',
    src: { project: project.replace('- target: NearWidget', ''),
           info, attrs, bundle, status, live, appSide, appStore, widgetInfo },
    want: { widgetEmbedded: false },
  },
  {
    name: '④ AppStore 不再调 sync（小组件/灵动岛永远没数据）',
    src: { project, info, attrs, bundle, status, live, appSide,
           appStore: appStore.replace('NearLiveActivity.shared.sync(key: ak, text: at, phase: ap, sessionId: asid, name: anm)', 'noop()'),
           widgetInfo },
    want: { appStoreSync: false },
  },
  {
    name: '⑤ 灵动岛 UI 被删（只剩锁屏卡片）',
    src: { project, info, attrs, bundle, status,
           live: live.replace('dynamicIsland: {', 'someIsland: {'),
           appSide, appStore, widgetInfo },
    want: { liveActivityUI: false },
  },
  {
    name: '⑥ 扩展 Info.plist 不是 widgetkit-extension',
    src: { project, info, attrs, bundle, status, live, appSide, appStore,
           widgetInfo: widgetInfo.replace('com.apple.widgetkit-extension', 'com.apple.other') },
    want: { widgetTarget: false },
  },
];

let bad = 0;
for (const c of cases) {
  const all = Object.values(c.src).join('\n@@SPLIT@@\n');
  const hits = {};
  for (const [k, fn] of Object.entries(rules)) hits[k] = fn(all) || false;
  for (const [k, want] of Object.entries(c.want)) {
    const got = !!hits[k];
    if (got !== want) {
      bad++;
      console.log(`FAIL  ${c.name} · ${k} —— 期望 ${want}，实得 ${got}`);
    }
  }
  if (!bad) console.log(`PASS  ${c.name}`);
}

if (bad) {
  console.log(`\n反向验证没过 ${bad} 项 —— 判据不可信`);
  process.exit(1);
}
console.log('\n反向验证通过：小组件 + 灵动岛/实时活动的断言都会真的红');
