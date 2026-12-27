const element = id => document.getElementById(id);
const buttons = document.querySelectorAll("#actions button");

async function update(action) {
  buttons.forEach(button => { button.disabled = true; });
  try {
    const state = await chrome.runtime.sendMessage({ action });
    if (state.error) throw new Error(state.error);
    element("error").textContent = state.lastError || "";
    element("setup").hidden = state.allowed;
    element("actions").hidden = !state.allowed;
    element("status").textContent = !state.allowed ? "需授权" :
      state.active ? "已设置无痕代理" : "无痕代理未开启";
    element("status").classList.toggle("on", !!state.active);
    if (!state.allowed) return;
    element("off").hidden = !state.owned;
    element("hint").textContent = state.count
      ? "当前有 " + state.count + " 个无痕窗口，切换会影响全部窗口。"
      : "先在电脑端 HomeLink 选择「Chrome 无痕」，再打开网页。";
    if (state.blocked) {
      element("error").textContent = "代理由策略或其他扩展管理。";
      return;
    }
    if (state.busy) {
      setTimeout(() => update("state"), 400);
      return;
    }
  } catch (error) {
    element("status").textContent = "请检查设置";
    element("error").textContent = error.message;
  }
  buttons.forEach(button => { button.disabled = false; });
}

element("details").onclick = () => {
  chrome.tabs.create({ url: "chrome://extensions/?id=" + chrome.runtime.id });
};
buttons.forEach(button => { button.onclick = () => update(button.id); });
update("state");
