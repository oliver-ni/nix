// Sign-in, app approval and account setup for Kanidm, over its JSON API.
// The session stays in Kanidm's HttpOnly cookie; this page never keeps a token.

const main = document.querySelector("main");

function h(tag, props = {}, ...children) {
  const el = Object.assign(document.createElement(tag), props);
  el.append(...children.filter((c) => c != null));
  return el;
}

class ApiError extends Error {
  constructor(status, body) {
    super(`Kanidm answered ${status}`);
    this.status = status;
    this.body = body;
  }
}

async function send(path, body) {
  const res = await fetch(path, {
    method: body === undefined ? "GET" : "POST",
    headers: body === undefined ? {} : { "content-type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await res.text();
  let data = null;
  try {
    data = JSON.parse(text);
  } catch {}
  if (!res.ok) throw new ApiError(res.status, data);
  return { data, location: res.headers.get("location") };
}

const api = async (path, body) => (await send(path, body)).data;

function show(title, subtitle, ...children) {
  document.title = title;
  main.replaceChildren(
    h("p", { className: "site", textContent: "ochazuke" }),
    h("h1", { textContent: title }),
    ...(subtitle ? [h("p", { className: "muted", textContent: subtitle })] : []),
    ...children.filter(Boolean),
  );
  main.querySelector("input:not([hidden])")?.focus();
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
  if (alert) alert.textContent = "";
  try {
    await action();
  } catch (err) {
    if (alert?.isConnected) alert.textContent = messageOf(err);
    else fail(messageOf(err));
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
  h("button", { type: "button", textContent: label, className, onclick: () => run(onClick) });

const field = (label, props) => h("label", {}, label, h("input", { required: true, ...props }));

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
const codeOf = (data) => Number(data.code.replace(/\s/g, ""));

function fail(title) {
  show(title, null, button("Try again", () => location.reload(), "primary"));
}

// --- Sign in ---------------------------------------------------------------

const step = async (step) => (await api("/v1/auth", { step })).state;

function signIn(username = "", error = "") {
  show(
    "Sign in",
    null,
    form(
      [
        field("Username", {
          name: "username",
          value: username,
          autocomplete: "username webauthn",
          autocapitalize: "none",
          spellcheck: false,
        }),
      ],
      "Continue",
      ({ username }) => chooseMethod(username.trim()),
    ),
    alertLine(error),
  );
}

const METHODS = {
  passkey: "Use a passkey",
  password: "Use a password",
  passwordmfa: "Use a password and code",
  passwordbackupcode: "Use a backup code",
};

async function chooseMethod(username) {
  let state;
  try {
    state = await step({ init2: { username, issue: "cookie", privileged: false } });
  } catch (err) {
    if (err instanceof ApiError && err.status < 500) throw new Error("No account with that username");
    throw err;
  }
  const methods = Object.keys(METHODS).filter((m) => state.choose?.includes(m));
  if (methods.length === 0) throw new Error("This account can’t sign in here");
  if (methods.length === 1) return begin(username, methods[0]);
  show(
    "Sign in",
    username,
    ...methods.map((m, i) => button(METHODS[m], () => begin(username, m), i ? "" : "primary")),
    alertLine(),
    button("Back", () => signIn(username), "quiet"),
  );
}

const begin = async (username, method) => challenge(username, await step({ begin: method }));

async function challenge(username, state) {
  if (state.success) return start();
  if (state.denied) {
    // Kanidm locks an account for a few seconds after each wrong answer.
    const locked = state.denied.includes("temporarily locked");
    return signIn(
      username,
      locked ? "Too many tries. Wait a few seconds." : "That didn’t work. Try again.",
    );
  }

  const allowed = state.continue;
  const answer = async (cred) => challenge(username, await step({ cred }));
  const ask = (field, credOf) =>
    show(
      "Sign in",
      username,
      form([field], "Continue", (data) => answer(credOf(data))),
      alertLine(),
      button("Back", () => signIn(username), "quiet"),
    );

  const passkey = allowed.find((a) => a.passkey)?.passkey;
  if (passkey) {
    const useKey = async () => answer({ passkey: await getPasskey(passkey) });
    show(
      "Sign in",
      username,
      button("Use passkey", useKey, "primary"),
      alertLine(),
      button("Back", () => signIn(username), "quiet"),
    );
    return run(useKey);
  }
  if (allowed.includes("totp")) return ask(codeField(), (d) => ({ totp: codeOf(d) }));
  if (allowed.includes("backupcode")) {
    return ask(field("Backup code", { name: "code", autocomplete: "off" }), (d) => ({
      backupcode: d.code.trim(),
    }));
  }
  return ask(
    field("Password", { name: "password", type: "password", autocomplete: "current-password" }),
    (d) => ({ password: d.password }),
  );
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
  const request = Object.fromEntries(new URLSearchParams(location.search));
  let res;
  try {
    res = await send("/oauth2/authorise", request);
  } catch (err) {
    if (err.status === 401) return signIn();
    if (err.status === 403) {
      return show("You don’t have access to this app", null, signOutButton());
    }
    return fail("This sign-in link doesn’t work");
  }
  if (res.location) return location.replace(res.location);

  const consent = res.data.ConsentRequested;
  show(
    `Continue to ${consent.client_name}?`,
    consent.pii_scopes.includes("email") ? "Shares your email address" : null,
    button(
      "Continue",
      async () => {
        const { location: next } = await send("/oauth2/authorise/permit", consent.consent_token);
        location.replace(next);
      },
      "primary",
    ),
    alertLine(),
    signOutButton("Use another account"),
  );
}

const signOutButton = (label = "Sign out") =>
  button(
    label,
    async () => {
      await fetch("/ui/logout");
      signIn();
    },
    "quiet",
  );

// --- Signed in, with no app waiting ----------------------------------------

async function home() {
  let apps;
  try {
    apps = await api("/v1/self/_applinks");
  } catch (err) {
    if (err.status === 401) return signIn();
    throw err;
  }
  const links = apps.map((a) => a.Oauth2).filter(Boolean);
  show(
    "Signed in",
    null,
    ...links.map((a) =>
      h("a", { className: "button", href: a.redirect_url, textContent: a.display_name }),
    ),
    signOutButton(),
  );
}

// --- Account setup and reset -----------------------------------------------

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
      location.search = new URLSearchParams({ token: token.trim() });
    }),
    alertLine(),
  );
}

const row = (label, action, onClick) =>
  h("div", { className: "row" }, h("span", { textContent: label }), button(action, onClick, "quiet"));

function account(status) {
  const password = status.primary;
  const totps = password?.type_.PasswordMfa?.[0] ?? [];
  const passkeysOpen = status.passkeys_state === "Modifiable";
  const passwordOpen = status.primary_state === "Modifiable";
  const again = async (request) => account(await update(request));

  show(
    setupTitle,
    status.spn.split("@")[0],
    ...status.passkeys.map((k) =>
      row(k.tag, "Remove", () => again({ passkeyremove: k.uuid })),
    ),
    password && row("Password", "Change", () => newPassword(status)),
    ...totps.map((name) => row(name, "Remove", () => again({ totpremove: name }))),
    passkeysOpen &&
      button("Add a passkey", addPasskey, status.can_commit ? "" : "primary"),
    passwordOpen && !password && button("Set a password", () => newPassword(status)),
    passwordOpen && password && totps.length === 0 && button("Add a sign-in code", addTotp),
    status.can_commit &&
      status.dirty &&
      button(
        "Save",
        async () => {
          await api("/v1/credential/_commit", session);
          history.replaceState(null, "", "/ui/login");
          signIn(status.spn.split("@")[0]);
        },
        "primary",
      ),
    alertLine(),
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
    navigator.userAgent.match(/iPhone|iPad|Android|Macintosh|Windows|Linux/)?.[0] ?? "";
  const name = `${device.replace("Macintosh", "Mac")} passkey`.trim();
  const taken = existing.map((k) => k.tag);
  let candidate = name;
  for (let n = 2; taken.includes(candidate); n++) candidate = `${name} ${n}`;
  return candidate;
}

function newPassword(status) {
  show(
    status.primary ? "Change password" : "Set a password",
    status.spn.split("@")[0],
    form(
      [
        h("input", {
          name: "username",
          autocomplete: "username",
          value: status.spn.split("@")[0],
          hidden: true,
        }),
        field("Password", { name: "password", type: "password", autocomplete: "new-password" }),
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
    "Add a sign-in code",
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

function start() {
  if (location.pathname === "/ui/oauth2") return authorise();
  if (location.pathname === "/ui/reset") return setup();
  return home();
}

run(start);
