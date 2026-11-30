import { mountEvents } from "./events.js";

const apiOrigin = document.querySelector('meta[name="operations-api-origin"]').content;
const callback = new URL("/", location.origin).href;
const attemptKey = "electrit.operations.sign-in";
const callbackFields = ["code", "state", "error"];
const maximumAccountId = (1n << 128n) - 2n;
const idleMessage = "Your Operations credential stays in this tab.";

const signInPrompt = document.querySelector("#sign-in-prompt");
const signInButton = document.querySelector("#sign-in");
const signOutButton = document.querySelector("#sign-out");
const openEvents = document.querySelector("#open-events");
const openLookup = document.querySelector("#open-lookup");
const sessionCell = document.querySelector("#session");
const sessionState = document.querySelector("#session-state");
const signInMessage = document.querySelector("#sign-in-message");
const eventsView = document.querySelector("#events");
const eventsTitle = document.querySelector("#recent-events-title");
const lookup = document.querySelector("#lookup");
const lookupTitle = document.querySelector("#lookup-title");
const lookupForm = document.querySelector("#lookup-form");
const lookupFields = document.querySelector("#lookup-fields");
const accountInput = document.querySelector("#account-id");
const accountHelp = document.querySelector("#account-help");
const submitButton = document.querySelector("#submit-lookup");
const operationPanel = document.querySelector("#operation");
const operationId = document.querySelector("#operation-id");
const checkButton = document.querySelector("#check-operation");
const retryButton = document.querySelector("#retry-lookup");
const operationMessage = document.querySelector("#operation-message");
const operationReadout = document.querySelector("#operation-readout");
const operationResult = document.querySelector("#operation-result");

let session = null;
let expiryTimer;
let redemption;
let operation = null;
let operationBusy = false;

const events = eventsView && mountEvents(eventsView, { request, updateStatus, onUnauthorized: rejectSession });

class ApiError extends Error {
  constructor(status) {
    super(`Operations API returned HTTP ${status}`);
    this.status = status;
  }
}

function updateStatus(element, message, state = "idle") {
  element.parentElement.dataset.state = state;
  if (element.textContent !== message) element.textContent = message;
}

function showSignIn(label, message, state = "idle") {
  sessionCell.dataset.state = state;
  sessionState.textContent = label;
  updateStatus(signInMessage, message, state);
}

function showAccountHelp(error) {
  if (error) {
    accountInput.setAttribute("aria-invalid", "true");
    accountHelp.dataset.state = "rejected";
    accountHelp.textContent = error;
    return;
  }
  accountInput.removeAttribute("aria-invalid");
  delete accountHelp.dataset.state;
  accountHelp.textContent = session ? "Enter a decimal TigerBeetle account ID." : "Sign in to enable account lookup.";
}

function renderSession() {
  const signedIn = session !== null;
  signInButton.hidden = signedIn;
  signInButton.disabled = false;
  signOutButton.hidden = !signedIn;
  if (signInPrompt) signInPrompt.hidden = signedIn;
  if (!events) openLookup.hidden = !signedIn;
  lookupFields.disabled = !signedIn;
  showAccountHelp();
  renderWorkspace();
}

function renderWorkspace(focus = false) {
  if (!events) return;
  const viewingEvents = location.hash !== "#lookup";
  eventsView.hidden = !viewingEvents;
  lookup.hidden = viewingEvents;
  const activeLink = viewingEvents ? openEvents : openLookup;
  const inactiveLink = viewingEvents ? openLookup : openEvents;
  activeLink.setAttribute("aria-current", "page");
  inactiveLink.removeAttribute("aria-current");
  events.update(session, viewingEvents);
  if (focus) (viewingEvents ? eventsTitle : lookupTitle).focus();
}

function clearSession(message, focusSignIn = false, state = "idle") {
  clearTimeout(expiryTimer);
  session?.controller.abort();
  session = null;
  operation = null;
  operationBusy = false;
  operationId.textContent = "";
  operationResult.textContent = "";
  operationReadout.hidden = true;
  updateStatus(operationMessage, "");
  lookupForm.reset();
  renderOperation();
  renderSession();
  showSignIn("Signed out", message, state);
  if (focusSignIn) signInButton.focus();
}

function rejectSession() {
  clearSession("Operations rejected this session. Sign in again to continue.", true, "rejected");
}

function base64url(bytes) {
  return btoa(String.fromCharCode(...bytes))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(/=+$/, "");
}

async function beginSignIn() {
  signInButton.disabled = true;
  showSignIn("Redirecting", "Opening GitHub sign-in through Operations…", "processing");
  try {
    sessionStorage.removeItem(attemptKey);
    const state = base64url(crypto.getRandomValues(new Uint8Array(32)));
    const verifier = base64url(crypto.getRandomValues(new Uint8Array(32)));
    const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(verifier));
    const authorize = new URL("/auth/github/authorize", apiOrigin);
    authorize.search = new URLSearchParams({
      redirect_uri: callback,
      state,
      code_challenge: base64url(new Uint8Array(digest)),
      code_challenge_method: "S256",
    });
    const view = location.hash === "#lookup" ? "lookup" : "events";
    sessionStorage.setItem(attemptKey, JSON.stringify({ state, verifier, view }));
    location.assign(authorize);
  } catch {
    signInButton.disabled = false;
    showSignIn("Signed out", "Could not start sign-in. Open this page over HTTPS with tab storage enabled.", "rejected");
  }
}

async function request(path, { method = "GET", body, token, signal } = {}) {
  const headers = new Headers();
  if (token) headers.set("Authorization", `Bearer ${token}`);
  if (body) headers.set("Content-Type", "application/json");
  const timeout = AbortSignal.timeout(15_000);
  const response = await fetch(new URL(path, apiOrigin), {
    method,
    headers,
    body: body && JSON.stringify(body),
    credentials: "omit",
    cache: "no-store",
    redirect: "error",
    signal: signal ? AbortSignal.any([signal, timeout]) : timeout,
  });
  if (!response.ok) throw new ApiError(response.status);
  return response.json();
}

async function finishSignIn(params) {
  showSignIn("Verifying", "Verifying your sign-in with Operations…", "processing");
  redemption = new AbortController();
  const { signal } = redemption;
  try {
    const cleanUrl = new URL(location.href);
    for (const field of callbackFields) cleanUrl.searchParams.delete(field);
    history.replaceState(null, "", cleanUrl);

    const saved = sessionStorage.getItem(attemptKey);
    sessionStorage.removeItem(attemptKey);
    const attempt = saved && JSON.parse(saved);
    const states = params.getAll("state");
    const codes = params.getAll("code");
    const errors = params.getAll("error");
    if (!attempt || states.length !== 1 || states[0] !== attempt.state ||
        !/^[A-Za-z0-9_-]{43}$/.test(attempt.verifier)) {
      showSignIn("Signed out", "This return does not match a sign-in in this tab. Start again here.", "rejected");
      return;
    }
    if (codes.length === 0 && errors.length === 1 && errors[0] === "access_denied") {
      showSignIn("Signed out", "GitHub sign-in was declined. You can try again when ready.", "attention");
      return;
    }
    if (codes.length !== 1 || !/^[a-f0-9]{64}$/.test(codes[0]) || errors.length !== 0) {
      showSignIn("Signed out", "The sign-in return is incomplete or invalid. Start sign-in again.", "rejected");
      return;
    }
    const grant = await request("/auth/github/redeem", {
      method: "POST",
      signal,
      body: { code: codes[0], redirect_uri: callback, code_verifier: attempt.verifier },
    });
    if (signal.aborted) return;
    if (grant?.token_type !== "Bearer" || typeof grant.access_token !== "string" ||
        !/^v4\.public\.[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)?$/.test(grant.access_token) ||
        !Number.isInteger(grant.expires_in) || grant.expires_in < 1 || grant.expires_in > 2_147_483) {
      throw new Error("Invalid credential response");
    }
    const lifetime = grant.expires_in * 1000;
    session = {
      token: grant.access_token,
      expiresAt: Date.now() + lifetime,
      controller: new AbortController(),
    };
    if (events && attempt.view === "lookup") history.replaceState(null, "", "#lookup");
    expiryTimer = setTimeout(() => clearSession("Your session expired. Sign in again to continue.", false, "attention"), lifetime);
    showSignIn("Signed in", "Your Operations session is ready.", "accepted");
  } catch (error) {
    if (signal.aborted) return;
    const message = error.status === 410
      ? "This sign-in code expired or was already used. Start sign-in again."
      : "Could not complete sign-in with Operations. Start sign-in again.";
    showSignIn("Signed out", message, "rejected");
  } finally {
    redemption = null;
    if (!signal.aborted) renderSession();
  }
}

function renderOperation() {
  operationPanel.hidden = operation === null;
  submitButton.disabled = operationBusy;
  checkButton.disabled = operationBusy;
  retryButton.hidden = !operation?.canRetry;
  retryButton.disabled = operationBusy;
}

async function runOperation(method) {
  if (!session || !operation || operationBusy) return;
  if (Date.now() >= session.expiresAt) {
    clearSession("Your session expired. Sign in again to continue.", true, "attention");
    return;
  }

  const activeSession = session;
  const activeOperation = operation;
  const submitting = method === "POST";
  const { id } = activeOperation.input;
  operationBusy = true;
  renderOperation();
  updateStatus(operationMessage, submitting ? "Submitting the lookup…" : "Checking the Operation…", "processing");

  try {
    const view = await request(submitting ? "/operations" : `/operations/${id}`, {
      method,
      body: submitting ? activeOperation.input : undefined,
      token: activeSession.token,
      signal: activeSession.controller.signal,
    });
    if (session !== activeSession) return;
    if (view?.id !== id || (view.state !== "SUBMITTED" && view.state !== "COMPLETED")) {
      throw new Error("Invalid Operation view");
    }
    activeOperation.canRetry = false;
    operationResult.textContent = JSON.stringify(view, null, 2);
    operationReadout.hidden = false;
    if (view.state === "SUBMITTED") {
      updateStatus(operationMessage, "Operation submitted. Check again for its Result.", "processing");
    } else if (view.result?.type === "FAILURE") {
      updateStatus(operationMessage, "Operation completed with a failure. See the Result below.", "rejected");
    } else {
      const state = view.result?.type === "SUCCESS" ? "accepted" : "idle";
      updateStatus(operationMessage, "Operation completed. See the Result below.", state);
    }
  } catch (error) {
    if (session !== activeSession) return;
    if (error.status === 401) {
      rejectSession();
      return;
    }
    if (submitting) {
      activeOperation.canRetry = error.status === undefined || error.status === 429 || error.status >= 500;
    }
    let message = error instanceof ApiError ? `${error.message}.` : "Could not reach or read the Operations API.";
    if (error.status === 404 && !submitting) message = "Operations could not find this Operation.";
    if (error.status === 429) message += " Wait before trying again.";
    if (submitting && activeOperation.canRetry) message += " Check the Operation or retry with the same UUID.";
    updateStatus(operationMessage, message, error.status === 429 ? "attention" : "rejected");
  } finally {
    if (session === activeSession) {
      operationBusy = false;
      renderOperation();
    }
  }
}

signInButton.addEventListener("click", beginSignIn);
signOutButton.addEventListener("click", () => clearSession("You signed out of this tab.", true));
window.addEventListener("hashchange", () => renderWorkspace(true));
if (!events) {
  openLookup.addEventListener("click", (event) => {
    event.preventDefault();
    lookupTitle.focus();
  });
}
checkButton.addEventListener("click", () => runOperation("GET"));
retryButton.addEventListener("click", () => runOperation("POST"));
accountInput.addEventListener("input", () => {
  if (accountInput.hasAttribute("aria-invalid")) showAccountHelp();
});

lookupForm.addEventListener("submit", (event) => {
  event.preventDefault();
  if (!session || operationBusy) return;

  const accountId = accountInput.value;
  let error;
  if (accountInput.validity.valueMissing) {
    error = "Enter an account ID.";
  } else if (!accountInput.validity.valid || accountId.startsWith("0")) {
    error = "Enter a positive decimal ID with no leading zeros.";
  } else if (BigInt(accountId) > maximumAccountId) {
    error = "Use an ID below 2¹²⁸ − 1.";
  }
  if (error) {
    showAccountHelp(error);
    accountInput.focus();
    return;
  }

  if (!operation?.canRetry || operation.accountId !== accountId) {
    operation = {
      accountId,
      input: { id: crypto.randomUUID(), name: "TigerBeetle", body: { lookup_accounts: [{ id: accountId }] } },
      canRetry: false,
    };
    operationId.textContent = operation.input.id;
    operationResult.textContent = "";
    operationReadout.hidden = true;
  }
  runOperation("POST");
});

window.addEventListener("pagehide", () => {
  redemption?.abort();
  if (session) clearSession(idleMessage);
});
window.addEventListener("pageshow", (event) => {
  if (event.persisted) clearSession(idleMessage);
});

const params = new URLSearchParams(location.search);
if (callbackFields.some((field) => params.has(field))) {
  renderWorkspace();
  finishSignIn(params);
} else {
  renderSession();
}
