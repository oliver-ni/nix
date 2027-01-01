// Sign-in, app approval and account pages for Kanidm, over the API it documents
// at /docs/swagger-ui. That leaves out how credential changes and app approval are
// sent; those follow the `kanidm` command's requests and the server's answers.
// The session stays in Kanidm's HttpOnly cookie; this page never keeps a token.

const main = document.querySelector("main");

function h(tag, props = {}, ...children) {
  const el = Object.assign(document.createElement(tag), props);
  el.append(...children.filter((c) => c != null));
  return el;
}

const ICONS = {
  password: '<rect x="4" y="10.5" width="16" height="10" rx="2.5"/><path d="M8 10.5V7.5a4 4 0 0 1 8 0v3"/>',
  passkey: '<circle cx="8" cy="15.5" r="4.5"/><path d="m11.2 12.3 8.3-8.3M16 7.5l3 3"/>',
  code: '<rect x="6.5" y="2.5" width="11" height="19" rx="2.5"/><path d="M10.5 18h3"/>',
  chevron: '<path d="m9.5 6 6 6-6 6"/>',
};

function icon(name) {
  const el = h("span", {
    className: `icon ${name}`,
    innerHTML: `<svg viewBox="0 0 24 24">${ICONS[name]}</svg>`,
  });
  el.ariaHidden = "true";
  return el;
}

function appIcon(name) {
  const el = h("span", { className: "app", textContent: name[0] });
  el.ariaHidden = "true";
  return el;
}

class ApiError extends Error {
  constructor(status, body) {
    super(`Kanidm answered ${status}`);
    this.status = status;
    this.body = body;
  }
}

async function send(path, body, method = body === undefined ? "GET" : "POST") {
  const res = await fetch(path, {
    method,
    headers: body === undefined ? {} : { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
  const data = await res.json().catch(() => null);
  if (!res.ok) throw new ApiError(res.status, data);
  return { data, location: res.headers.get("location") };
}

const api = async (...request) => (await send(...request)).data;

const MOTION = { duration: 380, easing: "cubic-bezier(0.2, 0.8, 0.2, 1)" };
const still = matchMedia("(prefers-reduced-motion: reduce)");

// Applies `change`, then glides the card and whatever stayed on it from where
// they were. New elements fade in from the stylesheet.
function morph(change) {
  const movable = () => [main, ...main.querySelectorAll("form > *, main > *")];
  const topOf = (el) => (el === main ? 0 : el.getBoundingClientRect().top - main.getBoundingClientRect().top);
  const first = main.childElementCount === 0;
  const before = new Map(
    movable()
      .filter((el) => el.offsetHeight && !el.classList.contains("offstage"))
      .map((el) => [el, { top: topOf(el), height: el.offsetHeight }]),
  );
  change();
  if (first || still.matches) return;
  const after = movable().map((el) => [el, topOf(el), el.offsetHeight]);
  for (const [el, top, height] of after) {
    const old = before.get(el);
    if (el === main) {
      if (old.height !== height) {
        el.animate([{ height: `${old.height}px` }, { height: `${height}px` }], MOTION);
      }
    } else if (old && height && el.tagName !== "FORM" && old.top !== top) {
      el.animate([{ transform: `translateY(${old.top - top}px)` }, { transform: "none" }], MOTION);
    }
  }
}

function shake() {
  if (still.matches) return;
  const x = [0, -10, 9, -7, 5, -2, 0].map((x) => ({ transform: `translateX(${x}px)` }));
  main.querySelector("[role=alert]")?.animate(x, { duration: 420, easing: "ease-out" });
}

function show(title, subtitle, ...children) {
  morph(() => render(title, subtitle, children));
  main.querySelector("input:not([tabindex='-1'])")?.focus();
}

const brand = h(
  "p",
  { className: "site" },
  h("img", { className: "mark", src: "/pkg/img/logo-square.svg", alt: "" }),
  "ochazuke",
);

// The logo stays put while everything below it changes.
function render(title, subtitle, children) {
  document.title = title;
  if (!brand.isConnected) main.append(brand);
  fadeOut([...main.children].slice(1));
  main.append(
    h("h1", { textContent: title }),
    ...(subtitle ? [h("p", { className: "muted", textContent: subtitle })] : []),
    ...children.filter(Boolean),
  );
}

// Takes `old` off the card and fades it out where it was.
function fadeOut(old) {
  if (still.matches || !old.length) return old.forEach((el) => el.remove());
  const { left, top, width } = main.getBoundingClientRect();
  const ghost = h("div", { className: "leaving", inert: true, ariaHidden: "true" });
  Object.assign(ghost.style, {
    left: `${left + scrollX}px`,
    top: `${top + scrollY}px`,
    width: `${width}px`,
  });
  ghost.append(brand.cloneNode(true), ...old);
  document.body.append(ghost);
  ghost.animate([{ opacity: 1 }, { opacity: 0 }], { duration: 140, easing: "ease-out" }).onfinish =
    () => ghost.remove();
}

const alertLine = (text = "") => {
  const el = h("p", { textContent: text });
  el.setAttribute("role", "alert");
  return el;
};

// Runs `action` with the page's buttons off, and shows what went wrong.
async function run(action) {
  const buttons = [...main.querySelectorAll("button")];
  const alert = main.querySelector("[role=alert]");
  buttons.forEach((b) => (b.disabled = true));
  try {
    await action();
    if (alert?.textContent && alert.isConnected) morph(() => (alert.textContent = ""));
  } catch (err) {
    if (!alert?.isConnected) return fail(messageOf(err));
    morph(() => (alert.textContent = messageOf(err)));
    shake();
  } finally {
    buttons.forEach((b) => (b.disabled = false));
  }
}

function messageOf(err) {
  if (err.name === "NotAllowedError") return "Passkey cancelled";
  if (err.name === "InvalidStateError") return "This device already has a passkey here";
  if (err instanceof ApiError || err instanceof TypeError) return "Something went wrong. Try again.";
  return err.message;
}

const button = (label, onClick, className = "") =>
  h("button", {
    type: "button",
    textContent: label,
    className,
    onclick: onClick && (() => run(onClick)),
  });

const choice = (iconName, label, onClick) => {
  const el = button("", onClick, "choice");
  el.append(icon(iconName), label);
  return el;
};

// The empty title stops Chrome's "Please fill out this field" hover tooltip.
const field = (label, props) => {
  const input = h("input", { id: props.name, required: true, ...props });
  input.setAttribute("title", "");
  return h("label", {}, label, input);
};

function form(fields, label, onSubmit) {
  return h(
    "form",
    {
      onsubmit: (e) => {
        e.preventDefault();
        run(() => onSubmit(Object.fromEntries(new FormData(e.target))));
      },
    },
    ...fields,
    h("button", { textContent: label, className: "primary" }),
  );
}

const codeField = () =>
  field("Code", {
    name: "code",
    inputMode: "numeric",
    autocomplete: "one-time-code",
    pattern: "[0-9 ]{6,7}",
  });
const usernameOf = ({ spn }) => spn.split("@")[0];
// In password forms so password managers know the account. Bitwarden ignores
// read-only boxes, so this one just doesn't take edits.
const usernameField = (value) =>
  field("Username", {
    name: "username",
    autocomplete: "username",
    value,
    tabIndex: -1,
    onbeforeinput: (e) => e.preventDefault(),
    oninput: (e) => (e.target.value = value),
  });
const codeOf = (data) => Number(data.code.replace(/\s/g, ""));

function fail(title) {
  show(title, null, button("Try again", () => location.reload(), "primary"));
}

// --- Sign in ---------------------------------------------------------------

const auth = async (step) => (await api("/v1/auth", { step })).state;

// Changing credentials needs a sign-in that asked for it.
const privileged = () => location.pathname === "/ui/update_credentials";

async function methodsOf(username) {
  try {
    const { choose = [] } = await auth({
      init2: { username, issue: "cookie", privileged: privileged() },
    });
    return choose;
  } catch (err) {
    if (err instanceof ApiError && err.status < 500) throw new Error("No account with that username");
    throw err;
  }
}

// What Kanidm accepts next, by kind. Passkeys come with their challenge.
const accepted = ({ continue: next = [] }) =>
  Object.fromEntries(next.flatMap((a) => (typeof a === "string" ? [[a, null]] : Object.entries(a))));

// Answers until Kanidm lets the person in or turns them away.
async function answer(state, answers) {
  while (state.continue) {
    const asked = accepted(state);
    const kind = Object.keys(asked).find((k) => k in answers);
    if (!kind) throw new Error("This account can’t sign in here");
    state = await auth({ cred: { [kind]: await answers[kind](asked[kind]) } });
  }
  if (state.success) return;
  // Kanidm locks an account for a few seconds after each wrong answer.
  const locked = state.denied?.includes("temporarily locked");
  throw new Error(locked ? "Too many tries. Wait a few seconds." : "That didn’t work. Try again.");
}

async function authenticate(username, method, answers) {
  await methodsOf(username);
  await answer(await auth({ begin: method }), answers);
  await start();
}

// Runs `action`, first asking the person to sign in again if Kanidm wants that.
async function sensitive(action) {
  try {
    await action();
  } catch (err) {
    if (err.status !== 403) throw err;
    await confirm(action);
  }
}

async function confirm(action) {
  const again = async () => (await api("/v1/reauth", "cookie")).state;
  const username = usernameOf(await api("/v1/self/_uat"));
  const asked = accepted(await again());
  const reply = async (answers) => {
    await answer(await again(), answers);
    await action();
  };
  const back = h("a", { className: "quiet", href: "/ui/profile", textContent: "Back" });

  if ("passkey" in asked) {
    const usePasskey = choice("passkey", "Use a passkey", () => reply({ passkey: getPasskey }));
    return show("Confirm it’s you", username, usePasskey, alertLine(), back);
  }
  const page = form(
    [
      usernameField(username),
      field("Password", { name: "password", type: "password", autocomplete: "current-password" }),
      "totp" in asked && codeField(),
    ].filter(Boolean),
    "Continue",
    async (data) => {
      try {
        await reply({ password: () => data.password, totp: () => codeOf(data) });
      } catch (err) {
        page.querySelectorAll("input:not([name=username])").forEach((i) => (i.value = ""));
        throw err;
      }
    },
  );
  show("Confirm it’s you", null, page, alertLine(), back);
}

function signIn(username = "", note = null) {
  const added = h("div", { className: "added" });
  const usePassword = choice("password", "Use a password");
  usePassword.type = "submit";
  const usePasskey = choice("passkey", "Use a passkey", async () => {
    if (!user.reportValidity()) return;
    const methods = await methodsOf(name());
    if (!methods.includes("passkey")) throw new Error("This account has no passkey");
    await authenticate(name(), "passkey", { passkey: getPasskey });
  });

  // The password box is in the page from the start, out of sight, so password
  // managers can fill it together with the username. Filling it opens it.
  const passwordField = field("Password", {
    name: "password",
    type: "password",
    autocomplete: "current-password",
    oninput: () => {
      if (!openFor && password.value && name()) run(openPassword);
    },
  });
  const password = passwordField.querySelector("input");
  // A click on the unopened box must not reach it, or managers offer to fill it.
  for (const type of ["mousedown", "click"]) {
    passwordField.addEventListener(
      type,
      (e) => {
        if (openFor || !e.isTrusted) return;
        e.preventDefault();
        e.stopPropagation();
      },
      true,
    );
  }
  let openFor = null;
  let opening = null;
  let submit = openPassword;

  function setOpen(username) {
    openFor = username;
    passwordField.classList.toggle("offstage", !username);
    passwordField.ariaHidden = username ? null : "true";
    password.tabIndex = username ? 0 : -1;
    password.required = !!username;
    usePassword.hidden = !!username;
  }

  const usernameField = field("Username", {
    name: "username",
    value: username,
    autocomplete: "username",
    autocapitalize: "none",
    spellcheck: false,
    oninput: () => {
      // Password managers refill the same name; only a new one starts over.
      if (!openFor || name() === openFor) return;
      morph(() => {
        added.replaceChildren();
        password.value = "";
        setOpen(null);
      });
      submit = openPassword;
    },
  });
  const user = usernameField.querySelector("input");
  const name = () => user.value.trim();

  const page = h(
    "form",
    {
      onsubmit: (e) => {
        e.preventDefault();
        run(() => submit());
      },
    },
    usernameField,
    passwordField,
    added,
    usePassword,
    usePasskey,
  );
  setOpen(null);

  function openPassword() {
    opening ??= addPassword().finally(() => (opening = null));
    return opening;
  }

  async function addPassword() {
    const username = name();
    const methods = await methodsOf(username);
    if (name() !== username) return;
    const method = ["password", "passwordmfa", "passwordbackupcode"].find((m) => methods.includes(m));
    if (!method) throw new Error("This account has no password");
    ask(method, method === "passwordmfa" && methods.includes("passwordbackupcode"));
  }

  function ask(method, offerBackup) {
    const second = {
      passwordmfa: codeField,
      passwordbackupcode: () => field("Backup code", { name: "code", autocomplete: "off" }),
    }[method]?.();
    morph(() => {
      added.replaceChildren(
        ...[
          second,
          h("button", { textContent: "Continue", className: "primary" }),
          offerBackup && button("Use a backup code", () => ask("passwordbackupcode"), "quiet"),
          h("p", { className: "or", textContent: "or" }),
        ].filter(Boolean),
      );
      setOpen(name());
    });
    ((password.value && second?.querySelector("input")) || password).focus();
    submit = async () => {
      const data = Object.fromEntries(new FormData(page));
      try {
        await authenticate(name(), method, {
          password: () => data.password,
          totp: () => codeOf(data),
          backupcode: () => data.code.trim(),
        });
      } catch (err) {
        [password, ...added.querySelectorAll("input")].forEach((i) => (i.value = ""));
        password.focus();
        throw err;
      }
    };
  }

  show("Sign in", note, page, alertLine());
}

async function getPasskey({ publicKey }) {
  return forKanidm(
    await navigator.credentials.get({
      publicKey: {
        ...publicKey,
        challenge: bytes(publicKey.challenge),
        allowCredentials: withBytes(publicKey.allowCredentials),
      },
    }),
  );
}

// WebAuthn takes and returns binary, Kanidm base64url. The browser's own
// converters (parseRequestOptionsFromJSON, toJSON) are missing in Safari
// before 18.4.
const bytes = (text) =>
  Uint8Array.from(atob(text.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
const text = (buffer) =>
  btoa(String.fromCharCode(...new Uint8Array(buffer)))
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
const withBytes = (credentials = []) => credentials.map((c) => ({ ...c, id: bytes(c.id) }));

function forKanidm({ id, rawId, type, response }) {
  const fields = ["clientDataJSON", "attestationObject", "authenticatorData", "signature", "userHandle"];
  return {
    id,
    rawId: text(rawId),
    type,
    response: Object.fromEntries(
      fields.filter((f) => response[f]).map((f) => [f, text(response[f])]),
    ),
    extensions: {},
  };
}

// --- App approval ----------------------------------------------------------

async function authorise() {
  let answer;
  try {
    answer = await send("/oauth2/authorise", Object.fromEntries(new URLSearchParams(location.search)));
  } catch (err) {
    if (err.status === 403) return show("You don’t have access to this app", null, signOutButton());
    if (err.status === 401 || !(err instanceof ApiError)) throw err;
    return fail("This sign-in link doesn’t work");
  }
  // Already approved: Kanidm says where to go straight away.
  if (answer.location) return location.replace(answer.location);

  const { client_name, pii_scopes, consent_token } = answer.data.ConsentRequested;
  const approve = async () =>
    location.replace((await send("/oauth2/authorise/permit", consent_token)).location);
  show(
    `Continue to ${client_name}?`,
    pii_scopes.includes("email") ? "Shares your email address" : null,
    button("Continue", approve, "primary"),
    alertLine(),
    signOutButton("Use another account"),
  );
}

const signOutButton = (label = "Sign out") =>
  button(
    label,
    async () => {
      await api("/v1/logout");
      signIn();
    },
    "quiet",
  );

// --- Signed in, with no app waiting ----------------------------------------

const link = (href, mark, label) =>
  h("a", { className: "button choice", href }, mark, label, icon("chevron"));

async function home() {
  const apps = (await api("/v1/self/_applinks")).map((a) => a.Oauth2).filter(Boolean);
  show(
    "Signed in",
    null,
    ...apps.map((a) => link(a.redirect_url, appIcon(a.display_name), a.display_name)),
    h("a", { className: "quiet", href: "/ui/profile", textContent: "Your account" }),
    signOutButton(),
  );
}

// --- Your account ----------------------------------------------------------

async function profile() {
  const { attrs } = (await api("/v1/self")).youare;
  const detail = (label, value, action) =>
    h(
      "div",
      { className: "row" },
      h("span", { className: "muted", textContent: label }),
      h("span", { className: "value", textContent: value }),
      action,
    );
  show(
    "Your account",
    null,
    detail("Username", attrs.name[0]),
    detail("Name", attrs.displayname[0], button("Edit", () => editName(attrs), "quiet")),
    attrs.mail && detail("Email", attrs.mail[0]),
    link("/ui/update_credentials", icon("password"), "Password and passkeys"),
    alertLine(),
    h("a", { className: "quiet", href: "/ui/apps", textContent: "Back" }),
  );
}

function editName({ uuid, displayname }) {
  const save = async (name) => {
    await api(`/v1/person/${uuid[0]}`, { attrs: { displayname: [name] } }, "PATCH");
    await profile();
  };
  show(
    "Your name",
    null,
    form(
      [field("Name", { name: "name", value: displayname[0], autocomplete: "name" })],
      "Save",
      ({ name }) => sensitive(() => save(name.trim())),
    ),
    alertLine(),
    button("Back", profile, "quiet"),
  );
}

async function credentials() {
  const { uuid } = await api("/v1/self/_uat");
  await sensitive(async () => {
    const [newSession, status] = await api(`/v1/person/${uuid}/_credential/_update`);
    session = newSession;
    setupTitle = "Password and passkeys";
    account(status);
  });
}

// --- Passwords, passkeys and codes, from a setup or reset link or signed in ---

let session;
let setupTitle;
const update = (request) => api("/v1/credential/_update", [request, session]);

async function setup() {
  const token = new URLSearchParams(location.search).get("token");
  if (!token) return resetCode();
  try {
    const [newSession, status] = await api("/v1/credential/_exchange_intent", token);
    session = newSession;
    setupTitle =
      status.primary || status.passkeys.length ? "Reset your sign-in" : "Set up your account";
    account(status);
  } catch (err) {
    if (err instanceof ApiError && err.status < 500) {
      return show("This link has expired or was already used", null);
    }
    throw err;
  }
}

function resetCode() {
  show(
    "Set up or reset your account",
    null,
    form([field("Code", { name: "token", autocomplete: "off" })], "Continue", ({ token }) => {
      return go(`/ui/reset?${new URLSearchParams({ token: token.trim() })}`);
    }),
    alertLine(),
  );
}

const row = (iconName, label, action, onClick) =>
  h("div", { className: "row" }, icon(iconName), h("span", { textContent: label }), button(action, onClick, "quiet"));

function account(status) {
  const password = status.primary;
  const totps = password?.type_.PasswordMfa?.[0] ?? [];
  const passkeysOpen = status.passkeys_state === "Modifiable";
  const passwordOpen = status.primary_state === "Modifiable";
  const again = async (request) => account(await update(request));

  show(
    setupTitle,
    usernameOf(status),
    ...status.passkeys.map((k) =>
      row("passkey", passkeyLabel(k, status.passkeys), "Remove", () =>
        again({ passkeyremove: k.uuid }),
      ),
    ),
    password && row("password", "Password", "Change", () => newPassword(status)),
    ...totps.map((name) =>
      row("code", totps.length === 1 ? "Authenticator app" : `Authenticator app (${name})`, "Remove", () =>
        again({ totpremove: name }),
      ),
    ),
    passwordOpen && !password && choice("password", "Set a password", () => newPassword(status)),
    passkeysOpen && choice("passkey", "Add a passkey", addPasskey),
    passwordOpen &&
      password &&
      totps.length === 0 &&
      choice("code", "Add an authenticator app", addTotp),
    status.can_commit &&
      status.dirty &&
      button(
        "Save",
        async () => {
          await api("/v1/credential/_commit", session);
          if (!privileged()) {
            history.replaceState(null, "", "/ui/login");
            return signIn(usernameOf(status));
          }
          history.replaceState(null, "", "/ui/profile");
          try {
            await profile();
          } catch (err) {
            // Kanidm ends the sessions a changed password or passkey had started.
            if (err.status !== 401) throw err;
            signIn(usernameOf(status), "Saved. Sign in again.");
          }
        },
        "primary",
      ),
    alertLine(),
    privileged() &&
      button(
        "Back",
        async () => {
          await api("/v1/credential/_cancel", session);
          await go("/ui/profile");
        },
        "quiet",
      ),
  );
}

async function addPasskey() {
  const { mfaregstate, passkeys } = await update("passkeyinit");
  const { publicKey } = mfaregstate.Passkey;
  try {
    const credential = await navigator.credentials.create({
      publicKey: {
        ...publicKey,
        challenge: bytes(publicKey.challenge),
        user: { ...publicKey.user, id: bytes(publicKey.user.id) },
        excludeCredentials: withBytes(publicKey.excludeCredentials),
      },
    });
    account(await update({ passkeyfinish: [passkeyName(passkeys), forKanidm(credential)] }));
  } catch (err) {
    await update("cancelmfareg");
    throw err;
  }
}

// Tells passkeys apart when removing one: "iPhone passkey", "iPhone passkey 2".
function passkeyName(existing) {
  const device =
    navigator.userAgent.match(/iPhone|iPad|Android|Macintosh|Windows|Linux/)?.[0] ?? "Unknown device";
  const name = `${device.replace("Macintosh", "Mac")} passkey`;
  const taken = existing.map((k) => k.tag);
  let candidate = name;
  for (let n = 2; taken.includes(candidate); n++) candidate = `${name} ${n}`;
  return candidate;
}

// "iPhone passkey 2" reads "Passkey (iPhone 2)", unless another is stored as "iPhone 2".
function passkeyLabel({ tag }, all) {
  const short = (name) => name.replace(/ passkey(?=( \d+)?$)/, "");
  const shared = all.filter((k) => short(k.tag) === short(tag)).length > 1;
  return `Passkey (${shared ? tag : short(tag)})`;
}

function newPassword(status) {
  // Password managers save the page's address, which mustn't hold the reset token.
  history.replaceState(null, "", location.pathname);
  show(
    status.primary ? "Change password" : "Set a password",
    null,
    form(
      [
        usernameField(usernameOf(status)),
        field("Password", {
          name: "password",
          type: "password",
          autocomplete: "new-password",
          // Bitwarden only saves a username it has seen an input event from.
          onchange: (e) => e.target.form.elements.username.dispatchEvent(new Event("input")),
        }),
        field("Repeat password", { name: "repeat", type: "password", autocomplete: "new-password" }),
      ],
      "Continue",
      async ({ password, repeat }) => {
        if (password !== repeat) throw new Error("The passwords don’t match");
        try {
          account(await update({ password }));
        } catch (err) {
          const problems = err.body?.passwordquality;
          if (problems) throw new Error(passwordProblem(problems));
          throw err;
        }
      },
    ),
    alertLine(),
    button("Back", () => account(status), "quiet"),
  );
}

function passwordProblem(problems) {
  const tooShort = problems.find((p) => p.tooshort)?.tooshort;
  return tooShort ? `Use at least ${tooShort} characters` : "That password is too easy to guess";
}

async function addTotp() {
  const { mfaregstate } = await update("totpgenerate");
  const uri = otpauth(mfaregstate.TotpCheck);
  const qr = qrcode(0, "M");
  qr.addData(uri);
  qr.make();

  show(
    "Authenticator app",
    null,
    h("img", { className: "qr", alt: "QR code", src: qr.createDataURL(6, 12) }),
    h("a", { className: "button", href: uri, textContent: "Open authenticator app" }),
    h("code", { textContent: base32(mfaregstate.TotpCheck.secret) }),
    form([codeField()], "Continue", async (data) => {
      const status = await update({ totpverify: [codeOf(data), "Authenticator"] });
      if (status.mfaregstate === "None") return account(status);
      if (status.mfaregstate === "TotpInvalidSha1") return account(await update("totpacceptsha1"));
      throw new Error("Wrong code");
    }),
    alertLine(),
    button("Back", async () => account(await update("cancelmfareg")), "quiet"),
  );
}

function otpauth({ accountname, issuer, secret, algo, step, digits }) {
  const query = `secret=${base32(secret)}&issuer=${encodeURIComponent(issuer)}&algorithm=${algo.toUpperCase()}&digits=${digits}&period=${step}`;
  return `otpauth://totp/${encodeURIComponent(issuer)}:${encodeURIComponent(accountname)}?${query}`;
}

function base32(bytes) {
  const bits = bytes.map((b) => b.toString(2).padStart(8, "0")).join("");
  return bits
    .match(/.{1,5}/g)
    .map((b) => "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"[parseInt(b.padEnd(5, "0"), 2)])
    .join("");
}

// ---------------------------------------------------------------------------

const PAGES = {
  "/ui/oauth2": authorise,
  "/ui/reset": setup,
  "/ui/profile": profile,
  "/ui/update_credentials": credentials,
};

async function start() {
  try {
    await (PAGES[location.pathname] ?? home)();
  } catch (err) {
    if (err.status !== 401) throw err;
    signIn();
  }
}

// Moves between these pages without reloading them. One at a time, so the last
// place asked for is the one that ends up on screen.
let arriving = Promise.resolve();
const arrive = () => (arriving = arriving.catch(() => {}).then(start));

function go(href) {
  if (href !== location.pathname) history.pushState(null, "", href);
  return arrive();
}

addEventListener("popstate", () => run(arrive));
main.addEventListener("click", (e) => {
  const href = e.target.closest("a")?.getAttribute("href");
  if (!href?.startsWith("/ui/") || e.ctrlKey || e.metaKey || e.shiftKey || e.altKey) return;
  e.preventDefault();
  run(() => go(href));
});

run(arrive);
