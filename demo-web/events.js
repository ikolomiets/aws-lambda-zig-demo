const maximumU32 = 4_294_967_295;
const maximumClasses = 31;
const maximumBodyBytes = 4_096;
const pollInterval = 1_000;
const pollTimeout = 60_000;
const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const eventStates = new Set(["creating", "ready", "failed"]);
const encoder = new TextEncoder();

function validUnsigned(value, maximum) {
  return Number.isSafeInteger(value) && value >= 0 && value <= maximum;
}

function validTransferId(value) {
  return typeof value === "string" && uuidPattern.test(value) &&
    value !== "00000000-0000-0000-0000-000000000000" &&
    value !== "ffffffff-ffff-ffff-ffff-ffffffffffff";
}

function parseUtc(value) {
  if (/^[0-9]+$/.test(value)) {
    const seconds = Number(value);
    return validUnsigned(seconds, Number.MAX_SAFE_INTEGER) ? seconds : NaN;
  }
  if (!/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(?::[0-9]{2})?Z$/.test(value)) return NaN;
  const isoWithSeconds = value.length === 17 ? value.slice(0, -1) + ":00Z" : value;
  const milliseconds = Date.parse(isoWithSeconds);
  if (Number.isNaN(milliseconds) || milliseconds < 0) return NaN;
  const date = new Date(milliseconds);
  return date.toISOString() === isoWithSeconds.replace("Z", ".000Z") ? milliseconds / 1_000 : NaN;
}

function formatUtc(seconds) {
  if (seconds === undefined) return "Unavailable";
  const date = new Date(seconds * 1_000);
  if (Number.isNaN(date.getTime())) return seconds + " Unix seconds";
  return date.toISOString().replace("T", " ").replace(".000Z", " UTC");
}

function validText(value, maximumBytes) {
  return typeof value === "string" && value.length > 0 &&
    value.isWellFormed() && encoder.encode(value).length <= maximumBytes;
}

function validTag(tag) {
  return validText(tag, 54) && !/[\u0000-\u001f\u007f-\u009f]/u.test(tag) &&
    tag !== "capacity" && tag !== "allocation";
}

function validEvent(event) {
  if (!event || typeof event.event_id !== "string" || !uuidPattern.test(event.event_id) ||
      !eventStates.has(event.state) || !validUnsigned(event.timeout_seconds, maximumU32) ||
      event.timeout_seconds === 0 || !event.classes || typeof event.classes !== "object" ||
      Array.isArray(event.classes)) return false;
  const classes = Object.entries(event.classes);
  if (classes.length < 1 || classes.length > maximumClasses ||
      !classes.every(([tag, total]) => validTag(tag) && validUnsigned(total, maximumU32) && total > 0)) return false;

  const timestamps = [event.created_at, event.sale_starts_at, event.sale_ends_at];
  if (event.description === undefined && timestamps.every((value) => value === undefined)) return true;
  return validText(event.description, 512) &&
    timestamps.every((value) => validUnsigned(value, Number.MAX_SAFE_INTEGER)) &&
    event.sale_starts_at < event.sale_ends_at;
}

function waitForPoll(delay, signal) {
  if (signal.aborted) return Promise.reject(signal.reason);
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      signal.removeEventListener("abort", abort);
      resolve();
    }, delay);
    function abort() {
      clearTimeout(timer);
      reject(signal.reason);
    }
    signal.addEventListener("abort", abort, { once: true });
  });
}

function retryable(error) {
  return !error.status || error.status === 429 || error.status >= 500;
}

function errorMessage(error) {
  if (error.status === 429) return "The Operations API is rate limiting requests.";
  if (error.status === 404) return "The Operations API could not find this Operation.";
  return error.status ? "The Operations API returned HTTP " + error.status + "." :
    "Could not reach or read the Operations API.";
}

export function mountEvents(root, { request, updateStatus, onUnauthorized }) {
  const find = (selector) => root.querySelector(selector);
  const recentTitle = find("#recent-events-title");
  const refreshButton = find("#refresh-events");
  const listNote = find("#recent-events-note");
  const listRegion = find("#event-list-region");
  const list = find("#event-list");
  const form = find("#create-event-form");
  const fields = find("#event-fields");
  const description = find("#event-description");
  const timeout = find("#event-timeout");
  const saleStart = find("#sale-start");
  const saleEnd = find("#sale-end");
  const classRows = find("#seat-class-rows");
  const classTemplate = find("#seat-class-row");
  const addClassButton = find("#add-seat-class");
  const submitButton = find("#submit-event");
  const stopButton = find("#stop-tracking-event");
  const viewCreatedButton = find("#view-created-event");
  const detailsTitle = find("#event-details-title");
  const detailsNote = find("#event-details-note");
  const lookupForm = find("#event-lookup-form");
  const lookupFields = find("#event-lookup-fields");
  const lookupInput = find("#event-lookup-id");
  const lookupError = find("#event-lookup-error");
  const readout = find("#event-readout");
  const detailClassRows = find("#detail-class-rows");
  const availabilitySection = find("#seat-availability");
  const checkSeatsButton = find("#check-seats");
  const availabilityResult = find("#availability-result");
  const availabilityRows = find("#availability-rows");
  const reservationSection = find("#seat-reservation");
  const reservationForm = find("#reservation-form");
  const reservationFields = find("#reservation-fields");
  const reservationClasses = find("#reservation-classes");
  const reservationEmpty = find("#reservation-empty");
  const reservationQuantity = find("#reservation-quantity");
  const submitReservation = find("#submit-reservation");
  const reservationSummary = find("#reservation-summary");
  const reservationId = find('[data-reservation-detail="reservation_id"]');
  const confirmationSection = find("#seat-confirmation");
  const confirmationForm = find("#confirmation-form");
  const confirmationFields = find("#confirmation-fields");
  const confirmationInput = find("#confirmation-reservation-id");
  const confirmationError = find("#confirmation-error");
  const recoveryId = find("[data-recovery-id]");
  const operationId = find("[data-operation-id]");

  let session = null;
  let listStarted = false;
  let selectedId = null;
  let availableClasses = null;
  let latestReservation = null;
  let selectionVersion = 0;
  let createdId = null;
  let nextClassNumber = 1;
  let fieldError = null;

  const recent = operationPanel("#recent-events-title");
  const create = operationPanel("#create-event-title");
  const details = operationPanel("#event-details-title");
  const availability = operationPanel("#seat-availability-title");
  const reservation = operationPanel("#seat-reservation-title");
  const confirmation = operationPanel("#seat-confirmation-title");
  const panels = [recent, create, details, availability, reservation, confirmation];

  function operationPanel(title) {
    const section = find(title).closest("section");
    const recovery = section.querySelector(":scope > [data-operation-recovery]");
    const panel = {
      status: section.querySelector(":scope > .status-row [data-operation-status]"),
      recovery,
      resume: recovery.querySelector("[data-resume]"),
      retry: recovery.querySelector("[data-retry]"),
      operation: null,
    };
    panel.resume.addEventListener("click", () => run(panel.operation, false));
    panel.retry.addEventListener("click", () => run(panel.operation, true));
    return panel;
  }

  function renderControls() {
    for (const panel of panels) {
      const operation = panel.operation;
      const paused = operation?.phase === "paused";
      panel.resume.hidden = !paused;
      panel.retry.hidden = !paused;
      panel.recovery.hidden = !paused && (panel !== create || !createdId);
    }
    refreshButton.disabled = !session || recent.operation?.phase === "active";
    lookupFields.disabled = !session;
    checkSeatsButton.disabled = !session || availabilitySection.hidden || availability.operation?.phase === "active";
    availability.status.parentElement.hidden = !availability.operation;
    const reservationPhase = reservation.operation?.phase;
    const selectedClass = reservationClasses.querySelector("input:checked")?.value;
    const available = availableClasses?.get(selectedClass)?.available;
    reservationSection.hidden = !availableClasses && !reservation.operation;
    reservationForm.hidden = !availableClasses;
    reservationFields.disabled = !session || !availableClasses || reservationPhase === "active" || reservationPhase === "paused";
    reservationQuantity.max = available ?? "";
    reservationQuantity.disabled = submitReservation.disabled = !available || reservationFields.disabled;
    reservation.status.parentElement.hidden = !reservation.operation;
    const confirmationPhase = confirmation.operation?.phase;
    confirmationSection.hidden = readout.hidden;
    confirmationFields.disabled = !session || confirmationSection.hidden ||
      confirmationPhase === "active" || confirmationPhase === "paused";
    confirmation.status.parentElement.hidden = !confirmation.operation;
    if (!confirmationFields.disabled && latestReservation?.event_id === selectedId &&
        confirmationInput.defaultValue !== latestReservation.reservation_id) {
      confirmationInput.defaultValue = latestReservation.reservation_id;
      confirmationInput.value = latestReservation.reservation_id;
      showConfirmationError();
    }
    const createPhase = create.operation?.phase;
    fields.disabled = !session || createPhase === "active" || createPhase === "paused";
    recoveryId.hidden = createPhase !== "paused";
    operationId.textContent = recoveryId.hidden ? "" : create.operation.input.id;
    stopButton.hidden = createPhase !== "paused";
    viewCreatedButton.hidden = !createdId;
  }

  function status(panel, label, message, color) {
    updateStatus(panel.status, label + " · " + message, color);
  }

  function begin(panel, body, consumeSuccess, afterFailure) {
    panel.operation?.controller.abort();
    panel.operation = {
      input: { id: crypto.randomUUID(), name: "SeatReservation", body },
      controller: new AbortController(),
      panel,
      consumeSuccess,
      afterFailure,
      phase: "new",
      submitted: false,
    };
    run(panel.operation, true);
  }

  function isCurrent(operation, owner) {
    return session === owner && operation.panel.operation === operation;
  }

  function acceptView(operation, view) {
    if (view?.id !== operation.input.id || view.name !== operation.input.name) {
      throw new Error("Invalid Operation identity");
    }
    const { panel } = operation;
    if (view.state === "SUBMITTED") {
      operation.submitted = true;
      status(panel, "SUBMITTED", "Waiting for the Result.", "attention");
      return false;
    }
    if (view.state !== "COMPLETED" || view.result?.payload == null ||
        !["SUCCESS", "FAILURE"].includes(view.result.type)) {
      throw new Error("Invalid Operation view");
    }

    const { type, payload } = view.result;
    if (type === "SUCCESS") {
      let message;
      let color = "accepted";
      try {
        message = operation.consumeSuccess(payload, operation.input.id) ?? "Result received.";
      } catch {
        message = "This page could not display the Result.";
        color = "attention";
      }
      status(panel, "COMPLETED", message, color);
    } else {
      const code = typeof payload.code === "string" ? payload.code : "The Operation returned a failure.";
      status(panel, "FAILED", code, "rejected");
      operation.afterFailure?.();
    }
    operation.phase = "settled";
    return true;
  }

  function pause(operation, message) {
    operation.phase = "paused";
    status(operation.panel, "POLLING PAUSED", message, "attention");
  }

  async function run(operation, submit) {
    if (!session || !operation || !["new", "paused"].includes(operation.phase)) return;
    const owner = session;
    const requestSignal = AbortSignal.any([owner.controller.signal, operation.controller.signal]);
    const options = { token: owner.token, signal: requestSignal };
    const path = "/operations/" + operation.input.id;
    const { panel } = operation;
    operation.phase = "active";
    renderControls();

    try {
      if (submit) {
        status(panel, "SUBMITTING", "Sending the Operation.", "processing");
        try {
          const view = await request("/operations", { ...options, method: "POST", body: operation.input });
          if (!isCurrent(operation, owner) || acceptView(operation, view)) return;
        } catch (error) {
          if (!isCurrent(operation, owner)) return;
          if (error.status === 401) return onUnauthorized();
          if (!retryable(error)) {
            operation.phase = "settled";
            status(panel, "REQUEST REJECTED", errorMessage(error), "rejected");
            return;
          }
          const label = operation.submitted ? "SUBMITTED" : "SUBMISSION UNCONFIRMED";
          status(panel, label, errorMessage(error) + " Checking the original Operation.", "attention");
        }
      }

      const deadline = AbortSignal.timeout(pollTimeout);
      const signal = AbortSignal.any([requestSignal, deadline]);
      let delay = submit ? pollInterval : 0;
      let backoff = pollInterval;
      while (true) {
        await waitForPoll(delay, signal);
        try {
          const view = await request(path, { ...options, signal });
          if (!isCurrent(operation, owner)) return;
          if (signal.aborted) throw signal.reason;
          if (acceptView(operation, view)) return;
          delay = pollInterval;
          backoff = pollInterval;
        } catch (error) {
          if (!isCurrent(operation, owner)) return;
          if (error.status === 401) return onUnauthorized();
          if (signal.aborted) throw signal.reason;
          if (!retryable(error)) {
            pause(operation, errorMessage(error) + " You can check again or retry the same submission.");
            return;
          }
          backoff = Math.min(10_000, backoff * 2);
          delay = Math.min(10_000, backoff + Math.random() * pollInterval);
          const label = operation.submitted ? "SUBMITTED" : "SUBMISSION UNCONFIRMED";
          status(panel, label, errorMessage(error) + " The next check will retry.", "attention");
        }
      }
    } catch (error) {
      if (!isCurrent(operation, owner)) return;
      const message = error.name === "TimeoutError"
        ? "The Result has not arrived. Resume polling to check again."
        : errorMessage(error);
      pause(operation, message);
    } finally {
      if (isCurrent(operation, owner)) renderControls();
    }
  }

  function markSelection() {
    for (const button of list.querySelectorAll("[data-event-id]")) {
      if (button.dataset.eventId === selectedId) button.setAttribute("aria-current", "true");
      else button.removeAttribute("aria-current");
    }
  }

  function showList(payload) {
    if (!Array.isArray(payload.events) || !payload.events.every(validEvent)) {
      throw new Error("Invalid Event list");
    }
    const focusedId = document.activeElement?.dataset.eventId;
    const rows = payload.events.map((event) => {
      const item = document.createElement("li");
      const button = document.createElement("button");
      button.type = "button";
      button.className = "event-row";
      button.dataset.eventId = event.event_id;
      const columns = [
        ["event-row-description", event.description ?? event.event_id],
        ["event-row-state", event.state],
        ["event-row-time", formatUtc(event.created_at)],
      ];
      for (const [className, value] of columns) {
        const field = document.createElement("span");
        field.className = className;
        field.textContent = value;
        button.append(field);
      }
      item.append(button);
      return item;
    });
    list.replaceChildren(...rows);
    markSelection();
    listRegion.hidden = rows.length === 0;
    listNote.hidden = rows.length > 0;
    listNote.textContent = "No Events found.";
    if (focusedId) {
      const replacement = rows.find((row) => row.firstElementChild.dataset.eventId === focusedId);
      (replacement?.firstElementChild ?? recentTitle).focus({ preventScroll: true });
    }
  }

  function refreshList() {
    listStarted = true;
    begin(recent, { command: "get_events" }, showList);
  }

  function renderClassRows(table, entries) {
    const rows = entries.map((cells) => {
      const row = document.createElement("tr");
      for (const value of cells) row.insertCell().textContent = String(value);
      return row;
    });
    table.replaceChildren(...rows);
  }

  function showDetails(event) {
    if (!validEvent(event) || event.event_id !== selectedId) throw new Error("Invalid Event details");
    const values = {
      ...event,
      description: event.description ?? "Unavailable",
      created_at: formatUtc(event.created_at),
      sale_starts_at: formatUtc(event.sale_starts_at),
      sale_ends_at: formatUtc(event.sale_ends_at),
      timeout_seconds: event.timeout_seconds + " s",
    };
    for (const field of readout.querySelectorAll("[data-detail]")) {
      field.textContent = values[field.dataset.detail];
    }
    renderClassRows(detailClassRows, Object.entries(event.classes));
    detailsNote.hidden = true;
    readout.hidden = false;
    availabilitySection.hidden = false;
  }

  function showAvailability(payload) {
    const { classes } = payload;
    if (payload.event_id !== selectedId || !classes || typeof classes !== "object" || Array.isArray(classes)) {
      throw new Error("Invalid seat availability");
    }
    const entries = Object.entries(classes);
    if (entries.length < 1 || entries.length > maximumClasses ||
        !entries.every(([tag, counts]) => validTag(tag) && validUnsigned(counts?.total, maximumU32) &&
          counts.total > 0 && validUnsigned(counts.available, counts.total))) {
      throw new Error("Invalid seat availability");
    }
    renderClassRows(availabilityRows, entries.map(([tag, { total, available }]) => [tag, total, available]));
    availabilityResult.hidden = false;
    availableClasses = new Map(entries);
    const choices = entries.map(([tag, { available }]) => {
      const label = document.createElement("label");
      label.className = "reservation-class";
      const radio = document.createElement("input");
      radio.type = "radio";
      radio.name = "reservation-class";
      radio.value = tag;
      radio.disabled = available === 0;
      radio.required = true;
      const name = document.createElement("span");
      name.className = "reservation-class-tag";
      name.textContent = tag;
      const count = document.createElement("span");
      count.className = "reservation-class-count";
      count.textContent = available + " available";
      label.append(radio, name, count);
      return label;
    });
    reservationClasses.replaceChildren(...choices);
    reservationForm.reset();
    reservationEmpty.hidden = entries.some(([, { available }]) => available > 0);
  }

  function checkAvailability() {
    begin(availability, { command: "check_seats", event_id: selectedId }, showAvailability);
  }

  function resetAvailability() {
    availability.operation?.controller.abort();
    availability.operation = null;
    availabilitySection.hidden = true;
    updateStatus(availability.status, "");
    availabilityResult.hidden = true;
    availabilityRows.replaceChildren();
    availableClasses = null;
    reservationClasses.replaceChildren();
    reservationForm.reset();
  }

  function showReservationSummary(body, id = "") {
    const values = { ...body, reservation_id: id };
    for (const field of reservationSummary.querySelectorAll("[data-reservation-detail]")) {
      field.textContent = values[field.dataset.reservationDetail] ?? "";
    }
    reservationId.parentElement.hidden = !id;
    reservationSummary.hidden = !body;
  }

  function showReservation(payload, body) {
    const id = payload.reservation_id;
    if (payload.event_id !== body.event_id || payload.class !== body.class || payload.quantity !== body.quantity ||
        !validTransferId(id)) {
      throw new Error("Invalid seat reservation");
    }
    latestReservation = { event_id: body.event_id, reservation_id: id };
    showReservationSummary(body, id);
    if (selectedId === body.event_id && !availabilitySection.hidden) checkAvailability();
  }

  function showConfirmationError(message = "") {
    confirmationError.textContent = message;
    confirmationError.hidden = !message;
    if (message) confirmationInput.setAttribute("aria-invalid", "true");
    else confirmationInput.removeAttribute("aria-invalid");
  }

  function resetConfirmation() {
    confirmation.operation?.controller.abort();
    confirmation.operation = null;
    confirmationInput.defaultValue = "";
    confirmationForm.reset();
    showConfirmationError();
    updateStatus(confirmation.status, "");
  }

  function showLookupError(message = "") {
    lookupError.textContent = message;
    lookupError.hidden = !message;
    if (message) lookupInput.setAttribute("aria-invalid", "true");
    else lookupInput.removeAttribute("aria-invalid");
  }

  function selectEvent(id, { userSelection = true, focusHeading = false } = {}) {
    if (id !== selectedId) resetConfirmation();
    selectedId = id;
    resetAvailability();
    if (userSelection) {
      selectionVersion += 1;
      lookupInput.value = id;
      showLookupError();
    }
    markSelection();
    readout.hidden = true;
    detailsNote.hidden = false;
    detailsNote.textContent = "Selected Event " + id;
    begin(details, { command: "get_event", event_id: id }, showDetails);
    if (focusHeading) detailsTitle.focus();
  }

  function updateClassButtons() {
    const onlyRow = classRows.children.length === 1;
    addClassButton.disabled = classRows.children.length >= maximumClasses;
    for (const button of classRows.querySelectorAll("[data-remove-class]")) button.disabled = onlyRow;
  }

  function addClass(focus) {
    const row = classTemplate.content.firstElementChild.cloneNode(true);
    const number = nextClassNumber++;
    for (const name of ["tag", "capacity"]) {
      const input = row.querySelector("[data-class-" + name + "]");
      const label = row.querySelector("[data-class-" + name + "-label]");
      const note = row.querySelector("[data-class-" + name + "-note]");
      input.id = "seat-class-" + number + "-" + name;
      label.htmlFor = input.id;
      label.textContent = "Seat Class " + number + " " + name;
      note.id = input.id + "-note";
      input.setAttribute("aria-describedby", note.id);
    }
    row.querySelector("[data-remove-class]").setAttribute("aria-label", "Remove Seat Class " + number);
    classRows.append(row);
    updateClassButtons();
    if (focus) row.querySelector("[data-class-tag]").focus();
  }

  function clearFieldError() {
    if (!fieldError) return;
    const { input, note, text, hidden } = fieldError;
    input.removeAttribute("aria-invalid");
    delete note.dataset.state;
    note.textContent = text;
    note.hidden = hidden;
    fieldError = null;
  }

  function reportFieldError(input, note, message) {
    fieldError = { input, note, text: note.textContent, hidden: note.hidden };
    input.setAttribute("aria-invalid", "true");
    note.dataset.state = "rejected";
    note.textContent = message;
    note.hidden = false;
    input.focus();
    return null;
  }

  function resetForm() {
    clearFieldError();
    form.reset();
    saleStart.value = new Date().toISOString().replace(/\.\d{3}Z$/, "Z");
    classRows.replaceChildren();
    nextClassNumber = 1;
    addClass(false);
  }

  function creationBody() {
    clearFieldError();
    if (!validText(description.value, 512)) {
      return reportFieldError(description, find("#description-note"), "Enter a description of 1–512 UTF-8 bytes.");
    }
    if (!timeout.validity.valid) {
      return reportFieldError(timeout, find("#timeout-note"), "Enter a whole number from 1 to 4,294,967,295.");
    }
    const startsAt = parseUtc(saleStart.value);
    const endsAt = parseUtc(saleEnd.value);
    if (Number.isNaN(startsAt)) {
      return reportFieldError(saleStart, find("#sale-start-note"), "Enter a valid UTC start time or Unix seconds.");
    }
    if (Number.isNaN(endsAt) || endsAt <= startsAt) {
      return reportFieldError(saleEnd, find("#sale-end-note"), "Enter a valid UTC end time after the start.");
    }
    const classes = new Map();
    for (const row of classRows.children) {
      const tag = row.querySelector("[data-class-tag]");
      const capacity = row.querySelector("[data-class-capacity]");
      if (!validTag(tag.value)) {
        return reportFieldError(tag, row.querySelector("[data-class-tag-note]"),
          "Use 1–54 UTF-8 bytes. Control characters and the tags capacity and allocation are reserved.");
      }
      if (classes.has(tag.value)) {
        return reportFieldError(tag, row.querySelector("[data-class-tag-note]"), "Each Seat Class tag must be unique.");
      }
      if (!capacity.validity.valid) {
        return reportFieldError(capacity, row.querySelector("[data-class-capacity-note]"),
          "Enter a whole number from 1 to 4,294,967,295.");
      }
      classes.set(tag.value, capacity.valueAsNumber);
    }

    const body = {
      command: "create_event",
      classes: Object.fromEntries(classes),
      timeout_seconds: timeout.valueAsNumber,
      description: description.value,
      sale_starts_at: startsAt,
      sale_ends_at: endsAt,
    };
    if (encoder.encode(JSON.stringify(body)).length <= maximumBodyBytes) return body;

    status(create, "FORM INVALID", "The serialized Event configuration exceeds 4,096 bytes.", "rejected");
    submitButton.focus();
    return null;
  }

  refreshButton.addEventListener("click", refreshList);
  list.addEventListener("click", (event) => {
    const button = event.target.closest("[data-event-id]");
    if (session && button) selectEvent(button.dataset.eventId, { focusHeading: true });
  });
  lookupInput.addEventListener("input", () => showLookupError());
  lookupForm.addEventListener("submit", (event) => {
    event.preventDefault();
    if (!session) return;

    const id = lookupInput.value.trim().toLowerCase();
    if (!uuidPattern.test(id)) {
      showLookupError(id ? "Enter a UUID with its hyphens." : "Enter an Event UUID.");
      lookupInput.focus();
      return;
    }
    selectEvent(id);
  });
  checkSeatsButton.addEventListener("click", () => {
    if (!checkSeatsButton.disabled) checkAvailability();
  });
  reservationClasses.addEventListener("change", renderControls);
  reservationForm.addEventListener("submit", (event) => {
    event.preventDefault();
    if (reservationFields.disabled || !reservationForm.reportValidity()) return;
    const tag = reservationClasses.querySelector("input:checked")?.value;
    const quantity = reservationQuantity.valueAsNumber;
    if (!validUnsigned(quantity, availableClasses.get(tag)?.available) || quantity === 0) return;
    const body = { command: "reserve_seats", event_id: selectedId, class: tag, quantity };
    showReservationSummary(body);
    begin(reservation, body, (payload) => showReservation(payload, body));
  });
  confirmationInput.addEventListener("input", () => showConfirmationError());
  confirmationForm.addEventListener("submit", (event) => {
    event.preventDefault();
    if (confirmationFields.disabled) return;

    const id = confirmationInput.value.trim();
    if (!validTransferId(id)) {
      showConfirmationError(id ? "Enter a valid lowercase reservation UUID with hyphens." : "Enter a reservation UUID.");
      confirmationInput.focus();
      return;
    }
    confirmationInput.value = id;
    showConfirmationError();
    const body = { command: "confirm_seats", event_id: selectedId, reservation_id: id };
    begin(confirmation, body, (payload) => {
      if (payload.event_id !== body.event_id) throw new Error("Invalid seat confirmation");
      const confirmationId = payload.confirmation_id;
      if (validTransferId(confirmationId) && confirmationId !== body.reservation_id) {
        return "Seats confirmed. Confirmation ID " + confirmationId + ".";
      }
      if (!Object.hasOwn(payload, "confirmation_id") && payload.reservation_id === body.reservation_id) {
        return "Seats confirmed.";
      }
      throw new Error("Invalid seat confirmation");
    });
  });
  addClassButton.addEventListener("click", () => addClass(true));
  classRows.addEventListener("click", (event) => {
    const remove = event.target.closest("[data-remove-class]");
    if (!remove) return;
    const row = remove.closest("tr");
    const nextRow = row.nextElementSibling ?? row.previousElementSibling;
    clearFieldError();
    row.remove();
    updateClassButtons();
    nextRow?.querySelector("[data-class-tag]").focus();
  });
  form.addEventListener("input", clearFieldError);
  form.addEventListener("submit", (event) => {
    event.preventDefault();
    if (fields.disabled) return;
    const body = creationBody();
    if (!body) return;
    const initialSelection = selectionVersion;
    createdId = null;
    begin(create, body, (payload, id) => {
      if (payload.event_id !== id) throw new Error("Invalid created Event ID");
      createdId = id;
      resetForm();
      if (selectionVersion === initialSelection) selectEvent(id, { userSelection: false });
      refreshList();
    }, refreshList);
  });
  viewCreatedButton.addEventListener("click", () => selectEvent(createdId, { focusHeading: true }));
  stopButton.addEventListener("click", () => {
    create.operation.controller.abort();
    create.operation = null;
    status(create, "TRACKING STOPPED", "The Operation can still finish. Refresh Recent Events to check.", "attention");
    renderControls();
    description.focus();
  });

  resetForm();
  return {
    update(nextSession, visible) {
      if (session !== nextSession) {
        for (const panel of panels) {
          panel.operation?.controller.abort();
          panel.operation = null;
        }
        session = nextSession;
        listStarted = false;
        selectedId = null;
        latestReservation = null;
        selectionVersion = 0;
        createdId = null;
        list.replaceChildren();
        listRegion.hidden = true;
        listNote.hidden = false;
        listNote.textContent = session ? "Your recent Events appear here." : "Sign in to load your Events.";
        readout.hidden = true;
        for (const field of readout.querySelectorAll("[data-detail]")) field.textContent = "";
        detailClassRows.replaceChildren();
        resetAvailability();
        showReservationSummary(null);
        updateStatus(reservation.status, "");
        resetConfirmation();
        detailsNote.hidden = false;
        detailsNote.textContent = session ? "Enter an Event UUID or select a recent Event." : "Sign in to look up an Event.";
        lookupForm.reset();
        showLookupError();
        resetForm();
        updateStatus(recent.status, session ? "Ready to load Events." : "Awaiting sign-in.");
        updateStatus(create.status, session ? "Ready to create an Event." : "Sign in to create an Event.");
        updateStatus(details.status, "No Event selected.");
      }
      renderControls();
      if (session && visible && !listStarted) refreshList();
    },
  };
}
