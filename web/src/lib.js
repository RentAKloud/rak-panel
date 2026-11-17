// Tiny JSON-driven front end: pages are JSON trees of HTML components, data comes from the panel API.

const state = { me: null, params: {}, routes: [], root: null };

// ---------- API ----------

export async function api(path, { method = "GET", body } = {}) {
  const res = await fetch("/api" + path, {
    method,
    headers: body ? { "Content-Type": "application/json" } : {},
    body: body ? JSON.stringify(body) : undefined,
  });
  let data = null;
  try {
    data = await res.json();
  } catch {}

  if (res.status === 401 && path !== "/auth/login") {
    state.me = null;
    if (location.pathname !== "/login") navigate("/login");
    throw new Error("Signed out");
  }
  if (!res.ok) {
    throw new Error(data?.error || `Request failed (${res.status})`);
  }
  return data;
}

// ---------- templating ----------

export function esc(value) {
  return String(value ?? "").replace(
    /[&<>"']/g,
    (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c],
  );
}

// Replaces {key} with the (escaped) value; unknown keys stay as they are
export function fill(template, data, encode = esc) {
  return template.replace(/\{([a-zA-Z_]\w*)\}/g, (all, key) => {
    if (!(key in data)) return all;
    const v = data[key];
    return encode(Array.isArray(v) ? v.join(", ") : v);
  });
}

function context(extra = {}) {
  return { ...state.params, me: state.me?.user, ...extra };
}

// ---------- router ----------

export function router(routes, root) {
  state.routes = routes;
  state.root = root;

  document.addEventListener("click", (e) => {
    const link = e.target.closest("a");
    const url = link?.getAttribute("href");
    if (!url || !url.startsWith("/") || url.startsWith("//") || link.target === "_blank") {
      return;
    }
    if (e.metaKey || e.ctrlKey || e.shiftKey) return;
    e.preventDefault();
    navigate(url);
  });

  // executes for both back and forward
  window.addEventListener("popstate", () => renderRoute());

  renderRoute();
}

export function navigate(url) {
  // the API and phpMyAdmin are not pages of this app
  if (url.startsWith("/api/") || url.startsWith("/phpmyadmin")) {
    location.href = url;
    return;
  }
  const [, params] = findRoute(state.routes, url);
  history.pushState({ params }, "", url);
  renderRoute();
}

function findRoute(routes, target = location.pathname) {
  let params = {};

  const route = routes.find((r) => {
    const regx = new RegExp("^" + r.path.replaceAll(/:[^\/]*/g, "([^\/]*)") + "$");
    const matches = target.match(regx);

    if (matches) {
      r.path
        .match(/:([^\/]*)/gi)
        ?.map((p) => p.replace(":", ""))
        .forEach((param, i) => {
          params[param] = decodeURIComponent(matches[i + 1]);
        });
      return true;
    }
    return false;
  });

  return [route, params];
}

export async function renderRoute() {
  const root = document.querySelector(state.root);
  const notFound = state.routes.find((r) => r.path === "404");
  let [route, params] = findRoute(state.routes);
  state.params = params;
  route ??= notFound;

  if (!route.public && !state.me) {
    try {
      state.me = await api("/auth/me");
    } catch (e) {
      if (e.message !== "Signed out") {
        root.innerHTML = `<p class="p-10">The panel is not reachable right now: ${esc(e.message)}</p>`;
      }
      return;
    }
  }
  if (route.admin && !state.me?.admin) route = notFound;

  if (route.component) {
    const path = location.pathname;
    let page;
    try {
      page = await jsonToHtml(await route.component());
    } catch (e) {
      if (e.message !== "Signed out") toast(e.message);
      return;
    }
    // a slower, older navigation must not overwrite a newer one
    if (path !== location.pathname) return;
    root.innerHTML = page.html;
    decorate(root);
    for (const script of page.scripts) {
      new Function("sac", `return (async () => { ${script}\n})()`)(sac).catch((e) => toast(e.message));
    }
  } else {
    root.innerHTML = route.html;
  }
}

async function jsonToHtml(json) {
  let result = "";
  const scripts = [];

  for (const node of json) {
    if (node.component) {
      let html = node.component;

      for (const slot of node.slots || []) {
        if (!html.includes(`{${slot.key}}`)) continue;
        html = html.replace(`{${slot.key}}`, () => slot.component);
        if (slot.script) scripts.push(slot.script);
      }

      if (node.children) {
        const inner = await jsonToHtml(node.children);
        scripts.push(...inner.scripts);
        html = html.replace("{children}", () => inner.html);
      }
      result += html;
    } else if (node.ele) {
      let inner = node.content || "";
      if (node.children) {
        const sub = await jsonToHtml(node.children);
        scripts.push(...sub.scripts);
        inner = sub.html;
      }
      result += `<${node.ele} ${Object.keys(node.attrs || {})
        .map((key) => `${key}="${node.attrs[key]}"`)
        .join(" ")}>${inner}</${node.ele}>`;
    } else if (node.loop) {
      // rows from the API ("fetch", route params allowed) or given in the page ("data")
      const data = node.fetch
        ? await api(fill(node.fetch, context(), encodeURIComponent))
        : node.data;
      const template = node.component || node.content;
      result += data.length
        ? data.map((d) => fill(template, d)).join("")
        : `<p class="text-base-content/60 py-4">${esc(node.empty || "Nothing here yet.")}</p>`;
    }

    if (node.script) scripts.push(node.script);
  }

  return { html: fill(result, context()), scripts };
}

// Things every page gets after it is rendered
export function decorate(root) {
  root.querySelectorAll("[data-admin]").forEach((el) => {
    if (!state.me?.admin) el.remove();
  });
  root.querySelectorAll("[data-time]").forEach((el) => {
    const d = new Date(el.dataset.time);
    if (!isNaN(d)) el.textContent = d.toLocaleString();
  });
  root.querySelectorAll("[data-bytes]").forEach((el) => {
    el.textContent = bytes(Number(el.dataset.bytes));
  });
  root.querySelectorAll("[data-host]").forEach((el) => {
    el.textContent = location.hostname;
  });
  root.querySelectorAll(`a[href='${location.pathname}']`).forEach((a) => a.classList.add("menu-active"));
}

function bytes(n) {
  const units = ["B", "KB", "MB", "GB", "TB"];
  let i = 0;
  while (n >= 1024 && i < units.length - 1) {
    n /= 1024;
    i++;
  }
  return `${i ? n.toFixed(1) : n} ${units[i]}`;
}

// ---------- actions ----------
// <form data-api="POST /sites" data-then="/websites/{domain}"> sends its fields as JSON.
// <button data-api="DELETE /sites/{domain}" data-confirm="..." data-then="/websites"> does the same without fields.
// data-then: a path (may use fields of the form and of the answer), or nothing to render the page again.

document.addEventListener("submit", (e) => {
  const form = e.target.closest("form[data-api]");
  if (!form) return;
  e.preventDefault();

  const body = {};
  for (const el of form.elements) {
    if (!el.name) continue;
    if (el.type === "checkbox") body[el.name] = el.checked;
    else if (el.value !== "") body[el.name] = el.dataset.prefix !== undefined ? `${state.me.user}_${el.value}` : el.value;
  }
  act(form, body, form.querySelector("button[type=submit], button:not([type])"));
});

document.addEventListener("click", (e) => {
  const button = e.target.closest("button[data-api]");
  if (button) act(button, {}, button);
});

async function act(el, body, button) {
  const ctx = context(body);
  if (el.dataset.confirm && !confirm(fill(el.dataset.confirm, ctx, String))) return;
  if (el.dataset.askPassword) {
    const password = await askPassword(fill(el.dataset.askPassword, ctx, String));
    if (!password) return;
    body = { ...body, password };
  }

  const [method, path] = el.dataset.api.split(" ");
  const error = el.querySelector?.("[data-error]");
  if (error) error.textContent = "";
  button?.classList.add("btn-disabled");
  button?.insertAdjacentHTML("afterbegin", '<span class="loading loading-spinner loading-sm"></span>');

  try {
    const answer = await api(fill(path, ctx, encodeURIComponent), {
      method,
      body: Object.keys(body).length ? body : undefined,
    });
    if (path === "/auth/login" || path === "/auth/logout") state.me = null;
    if (el.dataset.done) toast(fill(el.dataset.done, ctx, String), "success");
    if (el.dataset.then) navigate(fill(el.dataset.then, { ...ctx, ...answer }, String));
    else renderRoute();
  } catch (e) {
    if (e.message === "Signed out") return;
    if (error) error.textContent = e.message;
    else toast(e.message);
  } finally {
    button?.classList.remove("btn-disabled");
    button?.querySelector(".loading")?.remove();
  }
}

export function toast(message, kind = "error") {
  let box = document.querySelector("#toasts");
  if (!box) {
    box = document.createElement("div");
    box.id = "toasts";
    box.className = "toast toast-top toast-end z-50";
    document.body.append(box);
  }
  const item = document.createElement("div");
  item.className = kind === "error" ? "alert alert-error" : "alert alert-success";
  item.setAttribute("role", kind === "error" ? "alert" : "status");
  item.textContent = message;
  box.append(item);
  setTimeout(() => item.remove(), 6000);
}

function askPassword(title) {
  return new Promise((resolve) => {
    const dialog = document.createElement("dialog");
    dialog.className = "modal";
    dialog.innerHTML = `<form method="dialog" class="modal-box space-y-4">
      <h3 class="font-bold text-lg">${esc(title)}</h3>
      <input name="password" type="password" class="input w-full" minlength="8" required
        autocomplete="new-password" aria-label="New password" placeholder="At least 8 characters" />
      <div class="modal-action">
        <button type="button" class="btn" value="cancel">Cancel</button>
        <button class="btn btn-primary">Save</button>
      </div>
    </form>`;
    document.body.append(dialog);
    dialog.querySelector("button[type=button]").onclick = () => dialog.close("cancel");
    dialog.addEventListener("close", () => {
      const value = dialog.returnValue === "cancel" ? null : dialog.querySelector("input").value;
      dialog.remove();
      resolve(value || null);
    });
    dialog.showModal();
    // the modal fades in and can't take focus until it is visible
    const input = dialog.querySelector("input");
    const focus = (tries) => {
      input.focus();
      if (document.activeElement !== input && tries) setTimeout(() => focus(tries - 1), 50);
    };
    focus(20);
  });
}

// What page scripts get as `sac`
const sac = {
  api,
  esc,
  fill,
  navigate,
  toast,
  decorate,
  reload: renderRoute,
  get params() {
    return state.params;
  },
  get me() {
    return state.me;
  },
};
