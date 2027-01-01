// Text from clients, such as callsigns, only ever reaches the page as text nodes
function h(tag, attributes, ...children) {
  const element = document.createElement(tag);
  for (const [name, value] of Object.entries(attributes || {})) {
    if (name.startsWith("on")) element.addEventListener(name.slice(2), value);
    else if (value === true) element.setAttribute(name, "");
    else if (value !== false && value != null) element.setAttribute(name, value);
  }
  element.append(...children.flat().filter((child) => child != null && child !== false));
  return element;
}

const REFRESH = 5000;
const CERTIFICATE = "/ruby_tak-ca.crt";
const DEFAULT_GROUP = "__ANON__";
const MIN_PASSWORD_LENGTH = 8;
// The team colors that TAK clients offer
const TEAMS = {
  White: "#ffffff", Yellow: "#ffeb3b", Orange: "#ff8000", Magenta: "#ff00ff", Red: "#f02020", Maroon: "#7f0000", Purple: "#7f007f",
  "Dark Blue": "#00007f", Blue: "#2040ff", Cyan: "#00e5ff", Teal: "#007f7f", Green: "#00d000", "Dark Green": "#007f00", Brown: "#a0714f",
};
const PAGES = { connected: connectedPage, users: usersPage, files: filesPage, server: serverPage };

const app = document.getElementById("app");
let state = null;
let offline = false;
let connectStep = false; // the second step of the setup
let signedOut = false;
let shown = "";

// --- Talking to the server

async function request(path, params) {
  const options = params && { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(params) };
  let response, body;
  try {
    response = await fetch(path, { cache: "no-store", ...options });
  } catch {
    throw new Error("Can't reach the server. Check that it is running and try again.");
  }
  try { body = await response.json(); } catch { /* not from us */ }
  if (!response.ok || !body) throw new Error(body?.error || `The server answered with an error (${response.status}). Its log may say more.`);
  return body;
}

let changes = 0;
async function change(path, params = {}) {
  const next = await request(path, params);
  changes++;
  update(next);
}

async function refresh() {
  const before = changes;
  try {
    const next = await request("/api/state");
    offline = false;
    if (before === changes) update(next); // or it is older than what we have
  } catch (error) {
    offline = error.message;
    render();
  }
}

function update(next) {
  if (state?.username && !next.username) {
    signedOut = true;
    document.querySelectorAll("dialog").forEach((dialog) => dialog.close());
  }
  if (next.username) signedOut = false;
  state = next;
  render();
}

// --- Small pieces

function ago(iso) {
  const seconds = Math.max(0, (Date.now() - new Date(iso)) / 1000);
  if (seconds < 10) return "just now";
  if (seconds < 60) return `${Math.floor(seconds)} s ago`;
  if (seconds < 3600) return `${Math.floor(seconds / 60)} min ago`;
  if (seconds < 86400) return `${Math.floor(seconds / 3600)} h ago`;
  return `${Math.floor(seconds / 86400)} d ago`;
}

const date = (iso) => new Date(iso).toLocaleDateString(undefined, { dateStyle: "medium" });
const time = (iso) => h("time", { datetime: iso, title: new Date(iso).toLocaleString() }, ago(iso));
const groupName = (group) => (group === DEFAULT_GROUP ? "Default" : group);
const chips = (groups, admin) => h("div", { class: "chips" }, admin && h("span", { class: "chip admin" }, "Admin"), groups.map((group) => h("span", { class: "chip" }, groupName(group))));
const errorBox = () => h("p", { class: "notice error", role: "alert" });
const certificateButton = () => h("a", { class: "button", href: CERTIFICATE, download: true }, "Download certificate");

function team(name) {
  if (!name) return "None";
  const dot = h("span", { class: "dot" });
  dot.style.background = TEAMS[name] || "transparent";
  return h("span", { class: "team" }, dot, name);
}

function table(headings, rows) {
  return h("div", { class: "panel" }, h("table", {},
    h("thead", {}, h("tr", {}, headings.map((heading) => h("th", { scope: "col" }, heading)))),
    h("tbody", {}, rows.map((cells) => h("tr", {}, cells.map((cell, index) => h("td", { "data-label": headings[index] }, cell)))))));
}

let toastTimer;
function toast(message) {
  const element = document.getElementById("toast");
  element.textContent = message;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { element.textContent = ""; }, 5000);
}

let fields = 0;
function field(label, attributes, hint) {
  const id = `field-${++fields}`;
  const input = h("input", { id, name: id, required: true, "aria-describedby": hint && `${id}-hint`, ...attributes });
  const reveal = attributes.type === "password" && h("button", {
    type: "button", "aria-label": `Show ${label.toLowerCase()}`, "aria-pressed": "false",
    onclick: () => {
      const hidden = input.type === "password";
      input.type = hidden ? "text" : "password";
      reveal.textContent = hidden ? "Hide" : "Show";
      reveal.setAttribute("aria-pressed", hidden);
    },
  }, "Show");
  const element = h("div", { class: "field" }, h("label", { for: id }, label), h("div", { class: "joined" }, input, reveal), hint && h("p", { class: "muted small", id: `${id}-hint` }, hint));
  return { element, input };
}

const usernameField = (attributes, hint) => field("Username", { autocapitalize: "none", autocorrect: "off", spellcheck: "false", maxlength: 64, autocomplete: "username", ...attributes }, hint);

function form(submitLabel, action, content, extra, pendingLabel = "Saving…") {
  const error = errorBox();
  const submit = h("button", { class: "primary" }, submitLabel);
  return h("form", {
    class: "stack",
    onsubmit: async (event) => {
      event.preventDefault();
      if (submit.disabled) return;
      submit.disabled = true;
      submit.textContent = pendingLabel;
      error.textContent = "";
      try { await action(); } catch (problem) { error.textContent = problem.message; }
      submit.disabled = false;
      submit.textContent = submitLabel;
    },
  }, content, error, h("div", { class: "actions" }, extra, submit));
}

function openDialog(title, build) {
  const dialog = h("dialog", { "aria-label": title, onclose: () => dialog.remove() });
  const cancel = h("button", { type: "button", onclick: () => dialog.close() }, "Cancel");
  dialog.append(h("div", { class: "stack" }, h("h2", {}, title), build(dialog, cancel)));
  document.body.append(dialog);
  dialog.showModal();
}

function confirmDialog(title, message, label, action) {
  openDialog(title, (dialog, cancel) => form(label, async () => { await action(); dialog.close(); }, h("p", {}, message), cancel, "Working…"));
}

// --- Setup and sign-in

const gate = (wide, ...content) => h("div", { class: "gate camo" }, h("div", { class: "tape" }, "RUBYTAK"), h("main", { class: `card stack ${wide ? "wide" : ""}` }, content));
const setupCode = () => new URLSearchParams(location.hash.slice(1)).get("setup");

function progress(current) {
  return h("ol", { class: "progress" }, ["Create the admin", "Connect devices"].map((step, index) =>
    h("li", { class: index < current ? "done" : "", "aria-current": index === current && "step" }, `${index + 1}. ${step}`)));
}

function setupPage() {
  const code = setupCode();
  if (!code) {
    return gate(false, h("h1", {}, "This server isn't set up yet"),
      h("p", {}, "Open the setup link that RubyTAK shows in its terminal when it starts."),
      h("p", { class: "muted" }, "Can't find it? Restart the server to get a new link."));
  }
  const username = usernameField({ autofocus: true }, "Letters, digits and _ . @ - are allowed.");
  // No minlength, because an existing account can have a shorter one. The server checks new ones.
  const password = field("Password", { type: "password", autocomplete: "new-password" }, `At least ${MIN_PASSWORD_LENGTH} characters for a new account.`);
  return gate(false, progress(0),
    h("div", { class: "tight" }, h("h1", {}, "Create the admin account"),
      h("p", { class: "muted" }, "It manages this server, and you can use it in your TAK app too. If you already added an account in the terminal, enter that one to make it the admin.")),
    form("Create account", async () => {
      connectStep = true;
      try {
        await change("/api/setup", { code, username: username.input.value.trim(), password: password.input.value });
      } catch (error) {
        connectStep = false;
        throw error;
      }
    }, [username.element, password.element], null, "Creating…"));
}

function connectPage() {
  return gate(true, progress(1),
    h("div", { class: "tight" }, h("h1", {}, "Connect your devices"), h("p", { class: "muted" }, "You can come back to this under Server at any time.")),
    connectSteps(),
    h("div", { class: "actions" }, h("button", { class: "primary", onclick: () => { connectStep = false; location.hash = "connected"; render(); } }, "Finish setup")));
}

function connectSteps() {
  const { addresses, ports } = state.server;
  const url = `https://${addresses[0]}:${ports.admin}${CERTIFICATE}`;
  return h("ol", { class: "steps" },
    h("li", {}, h("strong", {}, "Trust this server"),
      h("p", {}, "RubyTAK created its own certificate. Every device has to trust it before it can connect."),
      h("p", {}, certificateButton()),
      h("p", {}, "To download it on the device itself, open ", h("code", {}, url)),
      h("p", { class: "muted small" }, "iPhone and iPad: install the profile in Settings, then turn on full trust under General, About, Certificate Trust Settings."),
      h("p", { class: "muted small" }, "Mac: open the file in Keychain Access, double-click it there, and choose Always Trust.")),
    h("li", {}, h("strong", {}, "Add a TAK server in the app"),
      h("dl", { class: "facts" },
        h("dt", {}, "Address"), h("dd", {}, addresses.map((address, index) => [index > 0 && " or ", h("code", {}, address)]).flat()),
        h("dt", {}, "Port"), h("dd", {}, h("code", {}, ports.streaming)),
        h("dt", {}, "Sign in"), h("dd", {}, "With a username and password from Users")),
      h("p", { class: "muted small" }, `Ports ${ports.enrollment} and ${ports.files} must be reachable too.`)));
}

function loginPage() {
  const username = usernameField({ autofocus: true });
  const password = field("Password", { type: "password", autocomplete: "current-password" });
  return gate(false, h("h1", {}, "Sign in"),
    signedOut && h("p", { class: "notice" }, "You were signed out. Sign in again to continue."),
    form("Sign in", () => change("/api/login", { username: username.input.value.trim(), password: password.input.value }),
      [username.element, password.element], null, "Signing in…"));
}

// --- Pages

function connectedPage() {
  const clients = state.clients;
  if (clients.length === 0) {
    return [h("h1", {}, "Connected"), h("div", { class: "panel empty" }, h("h2", {}, "Nobody is connected"),
      h("p", { class: "muted" }, "Devices show up here as soon as they connect."), h("a", { class: "button", href: "#server" }, "How to connect a device"))];
  }
  return [h("h1", {}, "Connected"), table(["Callsign", "Team", "User", "Groups", "Address", "Connected", "Last heard", ""], clients.map((client) => {
    const name = client.callsign || client.uid;
    return [
      h("strong", {}, name), team(client.team), client.username, chips(client.groups.filter((group) => group !== "admin")), h("code", {}, client.address),
      h("span", { class: "nowrap" }, time(client.connected_at)), h("span", { class: "nowrap" }, time(client.last_activity_at)),
      h("button", {
        class: "quiet danger", id: `disconnect-${client.id}`, "aria-label": `Disconnect ${name}`,
        onclick: () => confirmDialog(`Disconnect ${name}?`, "Most apps connect again by themselves after a moment. To keep someone out, remove their user instead.", "Disconnect",
          async () => { await change("/api/clients/disconnect", { id: client.id }); toast(`${name} was disconnected`); }),
      }, "Disconnect"),
    ];
  }))];
}

function usersPage() {
  const online = new Set(state.clients.map((client) => client.username));
  return [
    h("div", { class: "row" }, h("h1", {}, "Users"), h("button", { class: "primary", id: "add-user", onclick: () => userDialog() }, "Add user")),
    h("p", { class: "muted" }, "People see and message only those they share a group with."),
    table(["Username", "Groups", "Devices", "Status", ""], state.users.map((user) => [
      h("span", {}, h("strong", {}, user.name), user.name === state.username && h("span", { class: "muted" }, " (you)")),
      chips(user.groups, user.admin),
      user.devices === 0 ? h("span", { class: "muted" }, "None enrolled") : `${user.devices} enrolled`,
      online.has(user.name) ? h("span", { class: "online" }, "Connected") : h("span", { class: "muted" }, "Offline"),
      h("button", { id: `edit-${user.name}`, "aria-label": `Edit ${user.name}`, onclick: () => userDialog(user) }, "Edit"),
    ])),
  ];
}

function userDialog(user) {
  openDialog(user ? `Edit ${user.name}` : "Add user", (dialog, cancel) => {
    const self = user?.name === state.username;
    const username = usernameField({ autocomplete: "off" }, "Letters, digits and _ . @ - are allowed.");
    const password = user
      ? field("New password", { type: "password", autocomplete: "new-password", minlength: MIN_PASSWORD_LENGTH, required: false }, "Leave it empty to keep the current one.")
      : field("Password", { type: "password", autocomplete: "new-password", minlength: MIN_PASSWORD_LENGTH }, `At least ${MIN_PASSWORD_LENGTH} characters. You need to tell them.`);
    const chosen = user ? user.groups : [DEFAULT_GROUP];
    const known = [...new Set([DEFAULT_GROUP, ...state.users.flatMap(({ groups }) => groups)])];
    const boxes = known.map((group) => ({ group, box: h("input", { type: "checkbox", checked: chosen.includes(group) }) }));
    const extra = field("New group", { required: false, maxlength: 100, autocomplete: "off" }, "Optional. Creates a group and adds them to it.");
    const admin = h("input", { type: "checkbox", checked: user?.admin, disabled: self });

    const save = async () => {
      const groups = boxes.filter(({ box }) => box.checked).map(({ group }) => group).concat(extra.input.value.trim() || []);
      const access = { groups, admin: admin.checked };
      if (user) {
        if (password.input.value) await change("/api/users/password", { username: user.name, password: password.input.value });
        await change("/api/users/groups", { username: user.name, ...access });
      } else {
        await change("/api/users/add", { username: username.input.value.trim(), password: password.input.value, ...access });
      }
      toast(user ? `${user.name} was saved` : `${username.input.value.trim()} was added`);
      dialog.close();
    };

    const revoke = user?.devices > 0 && h("div", { class: "field" }, h("strong", {}, `${user.devices} ${user.devices === 1 ? "device" : "devices"} enrolled`), h("div", {}, h("button", {
      type: "button",
      onclick: () => {
        dialog.close();
        confirmDialog(`Revoke the certificates of ${user.name}?`, "All their devices are disconnected and have to enroll again. Anyone who knows the password can do that, so if a device was lost, change the password too.", "Revoke certificates",
          async () => { await change("/api/users/revoke", { username: user.name }); toast(`The certificates of ${user.name} were revoked`); });
      },
    }, "Revoke certificates")));

    const remove = user && !self && h("button", {
      type: "button", class: "quiet danger start",
      onclick: () => {
        dialog.close();
        confirmDialog(`Remove ${user.name}?`, "Their devices are disconnected and have to enroll again, even if you add the same name later. Files they shared stay.", "Remove user",
          async () => { await change("/api/users/remove", { username: user.name }); toast(`${user.name} was removed`); });
      },
    }, "Remove user");

    return form(user ? "Save" : "Add user", save, [
      !user && username.element, password.element,
      h("fieldset", {}, h("legend", {}, "Groups"), h("div", { class: "checks" }, boxes.map(({ group, box }) => h("label", { class: "check" }, box, groupName(group))))),
      extra.element,
      h("div", {}, h("label", { class: "check" }, admin, "Can manage this server"), self && h("p", { class: "muted small" }, "You can't take away your own access.")),
      revoke,
    ].filter(Boolean), [remove, cancel]);
  });
}

function size(bytes) {
  const units = ["bytes", "KB", "MB", "GB", "TB"];
  let unit = 0;
  while (bytes >= 1024 && unit < units.length - 1) { bytes /= 1024; unit++; }
  return `${unit > 0 && bytes < 10 ? bytes.toFixed(1) : Math.round(bytes)} ${units[unit]}`;
}

function filesPage() {
  const files = state.files;
  // The same file counts once, no matter how many people shared it
  const used = [...new Map(files.map((file) => [file.hash, file.size])).values()].reduce((sum, bytes) => sum + bytes, 0);
  const intro = [h("h1", {}, "Files"), h("p", { class: "muted" }, `${size(used)} of ${size(state.server.storage_limit)} used.`)];
  if (files.length === 0) {
    return [...intro, h("div", { class: "panel empty" }, h("h2", {}, "No shared files"), h("p", { class: "muted" }, "Files and data packages that people share from their TAK apps show up here."))];
  }
  return [...intro, table(["Name", "Shared by", "Shared with", "Size", "Shared", ""], files.map((file) => [
    h("strong", {}, file.name), file.submitter, file.private ? "People they sent it to" : "Their groups",
    h("span", { class: "nowrap" }, size(file.size)), h("span", { class: "nowrap" }, time(file.submitted_at)),
    h("button", {
      class: "quiet danger", id: `remove-${file.hash}-${file.submitter}`, "aria-label": `Remove ${file.name}`,
      onclick: () => confirmDialog(`Remove ${file.name}?`, "Nobody can download it any more, including from missions. This can't be undone.", "Remove file",
        async () => { await change("/api/files/remove", { hash: file.hash }); toast(`${file.name} was removed`); }),
    }, "Remove"),
  ]))];
}

function serverPage() {
  const { version, started_at, ports, certificates } = state.server;
  return [h("h1", {}, "Server"), h("div", { class: "columns" },
    h("section", { class: "panel pad stack" }, h("h2", {}, "Connect a device"), connectSteps()),
    h("section", { class: "panel pad stack" }, h("h2", {}, "Status"), h("dl", { class: "facts" },
      h("dt", {}, "Version"), h("dd", {}, version),
      h("dt", {}, "Started"), h("dd", {}, time(started_at)),
      h("dt", {}, "Certificate"), h("dd", {}, `Valid until ${date(certificates.server)}`),
      h("dt", {}, "Authority"), h("dd", {}, `Valid until ${date(certificates.ca)}`)),
    h("h2", {}, "Ports"), h("dl", { class: "facts" },
      h("dt", {}, "Streaming"), h("dd", {}, h("code", {}, ports.streaming)),
      h("dt", {}, "Enrollment"), h("dd", {}, h("code", {}, ports.enrollment)),
      h("dt", {}, "Files"), h("dd", {}, h("code", {}, ports.files)),
      h("dt", {}, "This page"), h("dd", {}, h("code", {}, ports.admin)))))];
}

function expiryNotice() {
  const days = Math.floor((new Date(state.server.certificates.server) - Date.now()) / 86400000);
  if (days >= 30) return null;
  return h("p", { class: "notice error" }, days < 0 ? "The server certificate has expired, so devices can't connect." : `The server certificate expires in ${days} days. Devices can't connect after that.`);
}

function shell() {
  const page = location.hash.slice(1) in PAGES ? location.hash.slice(1) : "connected";
  const link = (name, label, count) => h("a", { href: `#${name}`, id: `nav-${name}`, "aria-current": page === name && "page" }, label, count != null && h("span", { class: "count" }, count));
  return h("div", {},
    h("header", { class: "top" },
      h("div", { class: "band camo" }, h("div", { class: "wrap row" }, h("div", { class: "tape" }, "RUBYTAK"),
        h("div", { class: "account" }, h("span", {}, state.username), h("button", { class: "quiet", id: "sign-out", onclick: () => signOut() }, "Sign out")))),
      h("div", { class: "wrap" }, h("nav", { "aria-label": "Main" }, link("connected", "Connected", state.clients.length), link("users", "Users", state.users.length), link("files", "Files", new Set(state.files.map((file) => file.hash)).size), link("server", "Server")))),
    h("main", { class: "wrap stack" }, offline && h("p", { class: "notice error" }, "Can't reach the server. What you see may be out of date. Trying again…"), expiryNotice(), PAGES[page]()));
}

async function signOut() {
  try {
    await change("/api/logout");
    signedOut = false;
    render();
  } catch (error) { toast(error.message); }
}

// --- Rendering

function view() {
  if (!state) return ["loading", () => gate(false, h("p", {}, offline || "Loading…"))];
  if (!state.username) return state.setup ? [`setup ${setupCode()}`, setupPage] : [`login ${signedOut}`, loginPage];
  if (connectStep) return ["connect", connectPage];
  return [`${location.hash} ${offline} ${JSON.stringify(state)}`, shell];
}

// Draws the page again only if something on it changed, so that refreshing in the
// background never clears a form or moves the keyboard focus
function render() {
  const [key, build] = view();
  if (key === shown) {
    document.querySelectorAll("time").forEach((element) => { element.textContent = ago(element.dateTime); });
    return;
  }
  shown = key;
  const focused = document.activeElement?.closest("#app") && document.activeElement.id;
  app.replaceChildren(build());
  (document.getElementById(focused) || app.querySelector("[autofocus]"))?.focus();
}

addEventListener("hashchange", () => { render(); window.scrollTo(0, 0); });
setInterval(() => { if (!document.hidden) refresh(); }, REFRESH);
document.addEventListener("visibilitychange", () => { if (!document.hidden) refresh(); });
render();
refresh();
