const scope = "incognito_session_only";
const routes = {
  check: "https://4.ipw.cn/",
  bilibili: "https://www.bilibili.com/"
};
const proxy = { scheme: "socks5", host: "127.0.0.1", port: 29877 };
const settings = chrome.proxy.settings;
let busy = false;
let lastError = "";

async function inspect() {
  if (!await chrome.extension.isAllowedIncognitoAccess()) {
    return { allowed: false };
  }
  const windows = (await chrome.windows.getAll()).filter(w => w.incognito);
  if (!windows.length) {
    return { allowed: true, active: false, count: 0 };
  }
  const current = await settings.get({ incognito: true });
  const rules = current.value.rules;
  const target = rules?.singleProxy || rules?.fallbackProxy;
  const owned = current.levelOfControl === "controlled_by_this_extension";
  const active = owned && current.value.mode === "fixed_servers" &&
    target?.scheme === proxy.scheme && target.host === proxy.host && target.port === proxy.port;
  return {
    allowed: true, active, owned, count: windows.length,
    blocked: !owned && current.levelOfControl !== "controllable_by_this_extension"
  };
}

async function openPrivate(destination) {
  const before = await inspect();
  if (!before.allowed) throw new Error("请先允许扩展在无痕模式下运行。");
  if (before.blocked) throw new Error("代理设置由策略或其他扩展管理。");

  // Keep the destination unloaded until the session-only proxy has been confirmed.
  const win = await chrome.windows.create({ incognito: true, url: "about:blank" });
  if (!win?.incognito || !win.id) throw new Error("无法创建无痕窗口。");
  let changed = false;
  try {
    const state = await inspect();
    if (state.blocked || !state.allowed) throw new Error("无法控制无痕代理，请检查扩展权限或代理策略。");
    if (!state.active) {
      await settings.set({
        scope,
        value: { mode: "fixed_servers", rules: { singleProxy: proxy } }
      });
      changed = true;
    }
    if (!(await inspect()).active) throw new Error("代理未生效，请检查是否有其他代理扩展。");
    const [tab] = await chrome.tabs.query({ windowId: win.id, active: true });
    if (!tab?.incognito || !tab.id) throw new Error("未找到新建的无痕标签。");
    await chrome.tabs.update(tab.id, { url: destination });
  } catch (error) {
    if (changed) await settings.clear({ scope }).catch(() => {});
    await chrome.windows.remove(win.id).catch(() => {});
    throw error;
  }
}

async function dispatch(action) {
  if (action === "state") return { ...await inspect(), busy, lastError };
  if (busy) throw new Error("正在切换，请稍后再试。");
  busy = true;
  lastError = "";
  try {
    if (action === "off") {
      const state = await inspect();
      if (state.owned) await settings.clear({ scope });
    } else if (Object.hasOwn(routes, action)) {
      await openPrivate(routes[action]);
    } else {
      throw new Error("未知操作。");
    }
    await chrome.action.setBadgeText({ text: "" });
    return await inspect();
  } finally {
    busy = false;
  }
}

chrome.runtime.onMessage.addListener((message, sender, reply) => {
  if (sender.id !== chrome.runtime.id || sender.url !== chrome.runtime.getURL("popup.html")) return;
  dispatch(message.action).then(reply, error => {
    lastError = error.message || "请检查无痕权限。";
    chrome.action.setBadgeText({ text: "!" });
    reply({ error: lastError });
  });
  return true;
});
