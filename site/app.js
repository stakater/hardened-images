// The catalogue site (story S.1), Stakater Hardened Artifacts: images and Helm
// charts (owner, 2026-12-23). Renders what scripts/site-data.sh writes:
// catalog.json (images and charts), and details/<name>.json for one image's page. No dependencies,
// no build step. Every value from the data is set as text, never as HTML.
"use strict";

const SIGNER = "stakater/hardened-images/.github/workflows/build-certify.yaml";
const SEVERITIES = ["CRITICAL", "HIGH", "MEDIUM", "LOW", "NEGLIGIBLE", "UNKNOWN"];
// Licences that let anyone use, change and ship the software as long as the
// licence file and credits are kept. Anything else carries a duty to share
// source and was approved by a person (docs/licences-tldr.md).
const PERMISSIVE = ["Apache-2.0", "MIT", "BSD-2-Clause", "BSD-3-Clause", "ISC", "PostgreSQL"];
const LICENCE_GUIDE = "https://github.com/stakater/hardened-images/blob/main/docs/licences-tldr.md";
// How to keep a pinned release current with Renovate, Dependabot, Flux or Argo CD Image Updater (ADR-014, story R.3).
const CONSUMING_GUIDE = "https://github.com/stakater/hardened-images/blob/main/docs/consuming-releases.md";
const MAX_ROWS = 300;

function el(tag, attrs, ...children) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(attrs || {})) {
    if (value === null || value === undefined || value === false) continue;
    if (key === "class") node.className = value;
    else if (key.startsWith("on")) node.addEventListener(key.slice(2), value);
    else node.setAttribute(key, value === true ? "" : value);
  }
  for (const child of children.flat(Infinity)) {
    if (child === null || child === undefined || child === false) continue;
    node.append(child instanceof Node ? child : document.createTextNode(String(child)));
  }
  return node;
}

function svg(path, size) {
  const ns = "http://www.w3.org/2000/svg";
  const s = document.createElementNS(ns, "svg");
  for (const [k, v] of Object.entries({ width: size, height: size, viewBox: "0 0 20 20", fill: "none", "stroke-width": "2.2", "stroke-linecap": "round", "stroke-linejoin": "round", "aria-hidden": "true" })) s.setAttribute(k, v);
  const path1 = document.createElementNS(ns, "path");
  path1.setAttribute("d", path);
  s.append(path1);
  return s;
}
const tick = (size = 16) => svg("M4 10.5 8.2 14.5 16 5.5", size);

const latest = (image) => image.releases[0] || null;
// A private image (ADR-002 rev 24) is listed with its evidence, but the site
// gives no address that pulls it without credentials. Anything not declared
// public counts as private.
const isPrivate = (image) => image.visibility !== "public";
const PRIVATE_NOTE = "Available to customers through Stakater. Credentials are required; ask Stakater for access.";
// Every artifact is private (owner, 2026-12-31, story S.2): one line says so,
// as an invitation, instead of a pill on every row.
const ACCESS_URL = "https://www.stakater.com/contact/";
function accessLine() {
  return el("p", { class: "access" },
    el("strong", {}, "Get access: "),
    "every artifact is delivered to Stakater customers with credentials, signed and with its evidence. ",
    el("a", { href: ACCESS_URL }, "Request access →"));
}
const modules = (image) => image.deviations.reduce((n, d) => n + d.bumps.length, 0);
const fixes = (image) => image.deviations.flatMap((d) => d.fixes);
const upstreamName = (image) => image.upstream.repo.replace(/^https:\/\/github\.com\//, "");
const day = (iso) => (iso || "").slice(0, 10);
const when = (iso) => (iso || "").slice(0, 16).replace("T", " ") + " UTC";
const megabytes = (bytes) => (bytes ? Math.round(bytes / 1048576) + " MB" : "–");
const plural = (n, one, many) => n + " " + (n === 1 ? one : many);

// Exceptions (ADR-008 decision 6), from the image's VEX file. A temporary one
// means the release ships that vulnerability until its date; one that has run
// out is still shown, as run out. The date is compared when the page is read.
const temporary = (image) => (image.exceptions || []).filter((x) => x.temporary);
const inForce = (image) => temporary(image).filter((x) => x.expires && x.expires > new Date().toISOString());
const ranOut = (image) => temporary(image).filter((x) => !inForce(image).includes(x));
// The scan is by both of the build gate's scanners, trivy and grype, merged as the gate decides (scripts/site-data.sh).
// A scanner that could not read the image's operating system packages is not waited for; one that did not run is,
// and so is the compiled-in sources list grype must be given: zero from a scan that did not happen is not agreement.
const allRan = (scan) => (scan.scanners || []).length > 0 && scan.scanners.every((s) => s.state !== "failed") && scan.grypeSources !== false;
// The only result that may be called clean: scanned, nothing fixable critical
// or high by either scanner, both ran, and no temporary exception. tests/run.sh holds every such claim to it.
const clean = (scan, image) => scan.fixableCriticalHigh === 0 && allRan(scan) && temporary(image || {}).length === 0;
// What is missing from a scan that is not by both scanners, or null.
const missing = (scan) => (allRan(scan) ? null : "Not a full scan: "
  + ((scan.scanners || []).filter((s) => s.state === "failed").map((s) => s.name + " did not run")
    .concat(scan.grypeSources === false ? ["grype was not given the compiled-in sources list"] : []).join(", ") || "it does not say which scanners ran"));
const foundBy = (f) => ((f.by || []).length > 1 ? "both" : (f.by || [])[0] || "–");
const MERGE_RULE = "Each finding is counted once per vulnerability and package. It is fixable if either scanner says a fix exists, and it has the higher of the two severities: the build gate fails if either scanner reports one.";
const severityText = (x) => (x.severity ? " (" + x.severity[0] + x.severity.slice(1).toLowerCase() + ")" : "");
// What a page says about an image's temporary exceptions: nothing, or one line each for those in force and those run out.
function exceptionNotes(image) {
  const held = inForce(image), over = ranOut(image);
  const dates = [...new Set(held.map((x) => day(x.expires)))];
  const one = dates.length === 1;
  return [
    held.length ? "Ships with " + plural(held.length, "known vulnerability", "known vulnerabilities") + " under a temporary exception" + (one ? " until " + dates[0] : "") + ": "
      + held.map((x) => x.vulnerability + severityText(x) + (one ? "" : " until " + day(x.expires))).join(", ") : null,
    over.length ? plural(over.length, "temporary exception has", "temporary exceptions have") + " run out: "
      + over.map((x) => x.vulnerability + severityText(x) + (x.expires ? " on " + day(x.expires) : ", which has no date")).join(", ") : null,
  ].filter(Boolean);
}
const notScannedText = (scan) => (scan && scan.status === "not-assessed"
  ? "No scanner could read the operating system packages of the newest release when this page was generated, so it is not assessed. That is not a clean result."
  : "The newest release could not be scanned when this page was generated. That is not a clean result.");

function ok(text) { return el("span", { class: "ok" }, tick(), text); }
function para(text, ...more) { return el("p", { class: "soft" }, text, ...more); }

function redhatText(image) {
  const s = image.redhat.status;
  if (s === "listed") return "Certified, listed by Red Hat";
  if (s === "not-listed") return "Submitted to Red Hat, not listed yet";
  if (s === "not-submitted") return "Not submitted to Red Hat";
  return "Red Hat status could not be read";
}
function redhatCell(image) {
  const s = image.redhat.status;
  return el("span", { class: s === "listed" ? "strong" : s === "not-listed" ? "bad" : "quiet" }, redhatText(image).replace(" to Red Hat", ""));
}

// The licence of the upstream project, and in a word what kind it is.
function licenceCell(image) {
  const id = image.upstream.license;
  const open = PERMISSIVE.includes(id);
  return [
    el("span", { class: open ? "pill" : "pill warn" }, id),
    el("div", { class: "sub" }, open ? "Permissive" : "Share-alike: source must stay available"),
  ];
}

function copyButton(text, label, small) {
  const button = el("button", { type: "button", class: small ? "copy small" : "copy", "aria-label": label }, "Copy");
  button.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(text);
      button.textContent = "Copied";
    } catch (e) {
      button.textContent = "Select and copy";
    }
    setTimeout(() => { button.textContent = "Copy"; }, 1800);
  });
  return button;
}

function table(headers, rows, cls) {
  return el("div", { class: "table-box" }, el("table", { class: cls || null },
    el("thead", {}, el("tr", {}, headers.map((h) => el("th", { scope: "col" }, h)))),
    el("tbody", {}, rows)));
}

function footer(data) {
  return [
    el("span", {}, "Generated " + when(data.generated)),
    el("span", {}, "from ", el("a", { href: data.source + "/tree/" + data.commit }, "commit " + data.commit.slice(0, 7))),
    data.offline ? el("span", { class: "bad" }, "Generated without the registry, GitHub or Red Hat: releases and statuses are not shown.") : null,
    el("span", {}, "Every release is tested under restricted pod security, or the security profile its page names, on a test cluster; an image says it ran on OpenShift only when a recorded run passed there."),
  ].filter(Boolean);
}

// ---------------------------------------------------------------- catalogue
// The product cards are in index.html itself (scripts/site-pages.sh, story
// S.2): search and the tabs All / Images / Helm charts only show or hide them.
function wireFinder() {
  const q = document.getElementById("q");
  const cards = Array.from(document.querySelectorAll("#cards .pcard"));
  const none = document.getElementById("none");
  const tabs = Array.from(document.querySelectorAll(".ftabs [data-show]"));
  if (!q || !cards.length) return;
  const state = { q: "", show: "all" };
  const count = (show) => cards.filter((c) => show === "all" || c.dataset.kind.split(" ").includes(show)).length;
  tabs.forEach((t) => { t.textContent = t.textContent.replace(/ \(\d+\)$/, "") + " (" + count(t.dataset.show) + ")"; });
  function draw() {
    const words = state.q.trim().toLowerCase().split(/\s+/).filter(Boolean);
    let shown = 0;
    for (const c of cards) {
      const ok = (state.show === "all" || c.dataset.kind.split(" ").includes(state.show)) && words.every((w) => c.dataset.search.includes(w));
      c.hidden = !ok;
      if (ok) shown += 1;
    }
    none.hidden = shown > 0;
    tabs.forEach((t) => t.setAttribute("aria-selected", String(t.dataset.show === state.show)));
  }
  q.addEventListener("input", (e) => { state.q = e.target.value; draw(); });
  tabs.forEach((t) => t.addEventListener("click", () => { state.show = t.dataset.show; draw(); }));
  draw();
}

function renderCatalog(data, root, foot) {
  wireFinder();
  root = document.getElementById("more") || root;
  // view: which tile filters the table ("all", "patched", "listed"); also in the URL hash.
  const VIEWS = { all: () => true, patched: (i) => i.deviations.length > 0, listed: (i) => i.redhat.status === "listed" };
  const state = { query: "", view: VIEWS[location.hash.slice(1)] ? location.hash.slice(1) : "all" };
  const patched = data.images.filter((i) => i.deviations.length > 0).length;
  const listed = data.images.filter((i) => i.redhat.status === "listed").length;

  // Each tile is a button that filters the table below to what it counts.
  const stats = el("div", { class: "stats", role: "group", "aria-label": "Show images" });
  const tiles = [["all", "Images built here", data.images.length], ["patched", "Patched ahead of upstream", patched], ["listed", "Listed by Red Hat", listed]];

  // Every image in one table, as before the product cards (S.1): each image's
  // newest release, licence, vulnerabilities, patches and evidence.
  const hero = el("section", { class: "hero", id: "table" },
    el("div", {},
      el("h2", {}, "Every image, in a table"),
      el("p", { class: "soft" }, "Each image is built from a pinned upstream commit on Red Hat UBI with the network off, tested as a running pod, scanned, signed, and published with the evidence. Each image's page says what was verified and what was not. ", el("a", { href: "charts.html" }, "Helm charts"), " that run these images are listed on their own page.")),
    stats);

  const tbody = el("tbody", {});
  const empty = el("p", { class: "quiet", hidden: true }, "No image matches.");

  function draw() {
    stats.replaceChildren(...tiles.map(([view, label, n]) => el("button", {
      type: "button", class: "stat", "aria-pressed": String(state.view === view),
      title: view === "all" ? "Show every image" : "Show only these images",
      onclick: () => {
        state.view = view;
        history.replaceState(null, "", view === "all" ? location.pathname + location.search : "#" + view);
        draw();
        document.getElementById("table").scrollIntoView({ behavior: "smooth" });
      },
    }, el("span", { class: "stat-label" }, label), el("span", { class: "stat-n" }, n))));
    const q = state.query.trim().toLowerCase();
    const rows = data.images.filter((i) =>
      VIEWS[state.view](i) &&
      (q === "" || i.name.toLowerCase().includes(q) || upstreamName(i).toLowerCase().includes(q) || (i.summary || "").toLowerCase().includes(q) || i.tags.some((t) => t.toLowerCase().includes(q))));
    empty.hidden = rows.length > 0;
    tbody.replaceChildren(...rows.map((i) => {
      const rel = latest(i);
      const n = modules(i);
      const href = "image.html?name=" + encodeURIComponent(i.name);
      const scan = i.scan && i.scan.status === "scanned" ? i.scan : null;
      return el("tr", {},
        el("th", { scope: "row" },
          el("a", { class: "name", href }, i.name),
          el("div", { class: "sub" }, upstreamName(i))),
        el("td", {}, el("span", { class: "mono nowrap" }, rel ? rel.tag : "not published"),
          i.container ? el("div", { class: "sub" }, megabytes(i.container.size) + " · " + i.container.architecture) : null),
        el("td", {}, licenceCell(i)),
        el("td", {},
          scan
            ? [clean(scan, i) ? ok("No fixable critical or high") : scan.fixableCriticalHigh > 0 ? el("span", { class: "bad" }, scan.fixableCriticalHigh + " fixable critical or high") : null,
              missing(scan) ? el("div", { class: "bad" }, missing(scan)) : null,
              el("div", { class: "sub" }, el("a", { href: href + "#cves" }, scan.total + " detected in all"))]
            : el("span", { class: "quiet" }, i.scan && i.scan.status === "not-assessed" ? "Not assessed: no scanner could read it" : "Scan could not be read"),
          exceptionNotes(i).map((note) => el("div", { class: "bad" }, note)),
          i.findings.status === "open" ? el("div", {}, el("a", { class: "bad", href: i.findings.url }, "Open re-scan finding")) : null),
        el("td", {}, n > 0 ? el("span", { class: "pill blue" }, plural(n, "module", "modules")) : el("span", { class: "quiet" }, "Not needed")),
        el("td", {}, i.signature === "verified" && rel && rel.provenance === "verified" ? ok("Signed, provenance verified")
          : i.signature === "unknown" || !rel || rel.provenance === "unknown" ? el("span", { class: "quiet" }, "Could not be read")
          : el("span", { class: "bad" }, "Not fully verified")),
        el("td", {}, redhatCell(i)));
    }));
  }

  const search = el("input", { id: "tq", type: "search", placeholder: "Image, upstream project, summary or tag", oninput: (e) => { state.query = e.target.value; draw(); } });
  const list = el("section", { id: "image-table", class: "stack" },
    el("div", { class: "tools" }, el("div", { class: "search" }, el("label", { for: "tq" }, "Search the table"), search)),
    el("div", { class: "table-box" }, el("table", { class: "wide" },
      el("thead", {}, el("tr", {}, ["Image", "Latest release", "Licence", "Vulnerabilities", "Patched ahead of upstream", "Evidence", "Red Hat"].map((h) => el("th", { scope: "col" }, h)))),
      tbody)),
    empty,
    el("p", { class: "small" }, "Vulnerabilities are from a scan of the newest release by trivy and grype, the build gate's two scanners, made when this page was generated. " + MERGE_RULE + " \"Fixable critical or high\" is what the build gate refuses; \"detected in all\" counts every severity, including ones with no fix available. A temporary exception is a vulnerability the release ships with until the date shown, accepted by a named owner; the image's page gives the reason. An image is certified only when Red Hat's catalogue lists it. The licence is the upstream project's; ", el("a", { href: LICENCE_GUIDE }, "what each licence lets you do"), "."));

  const stackCard = el("div", { class: "card", id: "stacks" },
    el("h2", {}, "Stacks: images tested together"),
    para("Some images only work as a set. A stack builds them from the same commit and runs them with each other on every change."),
    data.stacks.map((s) => el("div", { class: "inner" },
      el("strong", { class: "big" }, s.name),
      el("div", { class: "mono soft" }, s.images.join(" + ")))));

  const externalCard = el("div", { class: "card", id: "redhat" },
    el("h2", {}, "Used from Red Hat, not built here"),
    para("Where Red Hat ships an image we can use, we use it and say how far we could check it."),
    data.external.map((x) => {
      const scan = x.scan && x.scan.status === "scanned" ? x.scan : null;
      return el("div", { class: "inner" },
      el("div", { class: "row" }, el("strong", { class: "big" }, x.name + (scan && scan.version ? " " + scan.version : "")),
        scan ? (clean(scan) ? ok("No fixable critical or high") : el("span", { class: "pill warn" }, scan.fixableCriticalHigh + " fixable critical or high"))
          : el("span", { class: "pill warn" }, "Could not be scanned")),
      el("div", { class: "mono wrap-any soft" }, scan ? x.address + "@" + scan.digest : x.address),
      scan ? el("div", { class: "small" }, scan.total + " detected in all (" + SEVERITIES.filter((sev) => scan.bySeverity[sev]).map((sev) => scan.bySeverity[sev] + " " + sev.toLowerCase()).join(", ") + ") · " + scan.scanner + " · scanned " + when(scan.scannedAt))
        : el("div", { class: "small" }, "It could not be scanned when this page was generated. That is not a clean result."),
      scan && missing(scan) ? el("div", { class: "small bad" }, missing(scan)) : null,
      el("div", { class: "soft", style: "font-size:14px" }, x.note),
      x.more ? el("a", { href: x.more, style: "font-size:14px" }, "Details") : null);
    }));

  root.replaceChildren(hero, list, el("section", { class: "pair" }, stackCard, data.external.length ? externalCard : null));
  foot.replaceChildren(...footer(data));
  draw();
}

// ---------------------------------------------------------------- charts
// The Helm charts the factory builds (owner, 2026-12-23; ADR-012 rev 4): an
// upstream chart, wrapped so that it runs our images by approved digest, with
// every change to upstream's defaults recorded with its reason; or, where no
// upstream chart passes the bar, one the factory writes (source stakater,
// ADR-012 rev 6, its third case: the Redis chart, story C.3), which has no
// upstream at all. Every field is read with a guard, so one odd entry cannot
// break the page (it did, 2026-12-28). Charts are private, as the packages are
// (ADR-002 rev 23): the page gives no address and no command that pulls or
// installs one, only the customer notice.
function renderCharts(data, root, foot) {
  const charts = data.charts || [];
  const repoName = (url) => String(url || "").replace(/^https:\/\/github\.com\//, "");
  const ours = (c) => c.source === "stakater" || !c.upstream || !c.upstream.chart;
  const hero = el("section", { class: "hero" },
    el("div", {},
      el("h1", {}, "Helm charts that run our images"),
      el("p", { class: "lede" }, "Upstream's Helm chart, unchanged, wrapped so that its defaults run Stakater's images by approved digest. Every value the wrapper changes is recorded in the chart's ledger with its reason. A chart is tested by the chart test of each image that declares it: installed on a test cluster under restricted pod security with no route to the internet, every pod on the image under test, the chart's own helm test where it has one, the image's functional test against the install, and, where an earlier release of the chart is named, an upgrade from it. Where no upstream chart passes that bar, Stakater writes the chart itself, and its ledger records each design choice and why.")));

  const imageCell = (c) => (c.images || []).map((x) => el("div", {},
    x.inCatalogue ? el("a", { class: "mono", href: "image.html?name=" + encodeURIComponent(x.catalogue || x.name) }, x.name) : el("span", { class: "mono" }, x.name),
    x.job ? el("span", { class: "soft" }, " · " + x.job) : null,
    x.offByDefault ? el("div", { class: "sub" }, "Off by default (" + x.offByDefault + ")" + (x.inCatalogue ? "" : ": not built here")) : null,
    !x.offByDefault && !x.inCatalogue ? el("div", { class: "sub bad" }, "Not built here") : null));
  const testCell = (c) => (c.tests || []).length
    ? (c.tests || []).map((t) => el("div", {}, ok("Chart test with " + t.image), el("div", { class: "sub mono" }, t.script + (t.helmTest ? " · and its helm test" : ""))))
    : el("span", { class: "bad" }, "No image declares it: not tested");

  const rows = charts.map((c) => el("tr", {},
    el("th", { scope: "row" },
      el("span", { class: "name" }, c.name),
      el("div", { class: "sub" }, c.summary || "")),
    el("td", {}, el("span", { class: "mono nowrap" }, [(c.chart || {}).name || c.name, (c.chart || {}).version].filter(Boolean).join(" ")),
      (c.chart || {}).appVersion ? el("div", { class: "sub" }, "app " + c.chart.appVersion) : null,
      // The versions published at the registry (story DS.6), never an address.
      el("div", { class: "sub" }, (c.published || []).length ? "Published: " + c.published.join(", ") : "Not published yet")),
    ours(c)
      ? el("td", {}, el("a", { href: data.source + "/tree/" + data.commit + "/charts/" + encodeURIComponent(c.name) }, "Written by Stakater"),
          el("div", { class: "sub" }, "No upstream chart: the factory's own"),
          c.license ? el("div", { class: "sub" }, c.license) : null)
      : el("td", {}, el("span", { class: "mono nowrap" }, [c.upstream.chart, c.upstream.version].filter(Boolean).join(" ") || "Unknown"),
          c.upstream.repo ? el("div", { class: "sub" }, el("a", { href: c.upstream.repo }, repoName(c.upstream.repo))) : null,
          c.upstream.license || c.license ? el("div", { class: "sub" }, c.upstream.license || c.license) : null),
    el("td", {}, imageCell(c)),
    el("td", {}, ours(c) ? el("span", { class: "quiet" }, "Not a wrapper")
      : c.overrides > 0 ? el("span", { class: "pill blue" }, plural(c.overrides, "change", "changes")) : el("span", { class: "quiet" }, "None")),
    el("td", {}, testCell(c))));

  const list = el("section", { id: "charts", class: "stack" },
    charts.length
      ? [el("div", { class: "table-box" }, el("table", { class: "wide" },
          el("thead", {}, el("tr", {}, ["Chart", "Version", "Upstream chart", "Images it runs", "Changes to upstream's defaults", "Tests"].map((h) => el("th", { scope: "col" }, h)))),
          el("tbody", {}, rows))),
        el("p", { class: "small" }, PRIVATE_NOTE + " No chart is called certified: this site says certified only of an image Red Hat's catalogue lists. The ledger of each chart, ", el("span", { class: "mono" }, "charts/<name>/chart.yaml"), ", is in the ", el("a", { href: data.source + "/tree/" + data.commit + "/charts" }, "repository"), ".")]
      : el("p", { class: "quiet" }, "No charts published yet."));

  root.replaceChildren(hero, accessLine(), list);
  foot.replaceChildren(...footer(data));
}

// ---------------------------------------------------------------- one image
function overviewTab(image, rel) {
  const os = image.tests && image.tests.openshift; // newest passing OpenShift run, from the test history
  const scan = image.scan && image.scan.status === "scanned" ? image.scan : null;
  // What the newest release is known to ship: its temporary exceptions, and what the current scan counts.
  const known = [
    ...exceptionNotes(image).map((note) => note + ". The reason is on the CVEs tab."),
    scan && scan.fixableCriticalHigh > 0 ? "The current scan counts " + plural(scan.fixableCriticalHigh, "fixable critical or high finding", "fixable critical or high findings")
      + " in the newest release, one per affected package" + (inForce(image).length ? ", the excepted ones included." : ". They were published after the release was built, or the build gate's scanners did not report them then.") : null,
  ].filter(Boolean);
  const checks = [
    ["Built from the pinned source, with the network off", "Upstream " + image.upstream.version + " at commit " + image.upstream.commit.slice(0, 12) + ". Dependencies were fetched and hash-checked first; the build itself could not download anything."],
    ["Image test", "Labels, licence files, a non-root user, and it starts as an arbitrary user in group 0."],
    image.checks.securityProfile ? ["Runs under a declared security profile, not restricted pod security",
      "It needs root and these capabilities: " + image.checks.securityProfile.capabilities.join(", ") + ". " + image.checks.securityProfile.reason + " The test allows exactly that and checks every pod for more: no privilege escalation, a read-only root filesystem, nothing of the node."]
      : [image.checks.smoke === "own-deployment" ? "Deployed and brought up under restricted pod security" : "Runs as a pod under restricted pod security",
      image.checks.smoke === "own-deployment"
        ? "This image cannot be tested as one bare pod, so it is deployed the way it is meant to run, in a namespace that enforces restricted pod security."
        : "Arbitrary UID, read-only root filesystem, no capabilities; it becomes ready, answers its health endpoint and does not restart."],
    image.checks.functional ? ["Does its job", image.checks.functional] : null,
    image.stacks.length ? ["Works with the images it is deployed with", "Part of the " + image.stacks.join(", ") + " stack: built from the same commit as the others and run together with them."] : null,
    !temporary(image).length && (!scan || clean(scan, image)) ? ["CVE gate", "No fixable critical or high vulnerability when the release was built."]
      : temporary(image).length ? ["CVE gate, with an exception", "The gate refuses a fixable critical or high vulnerability unless a named owner accepted it, with a date, in the image's VEX file. This release was published with such an exception; it is listed below."] : null,
    ["Red Hat certification checks, dry run", "Run on every build. Passing them is not certification; see the Red Hat status above."],
    os ? ["Ran on OpenShift", "Release " + (os.tag || "unknown") + " passed every test on OpenShift " + os.version + " on " + day(iso(os.timestamp)) + (image.checks.securityProfile ? ": admitted under a security context constraint of the test's own that allows its declared profile and no more." : ": admitted under the restricted-v2 security context constraint, with a user ID the cluster assigned.") + " See the Tests tab."] : null,
  ].filter(Boolean);
  const gaps = [
    !os ? "It has not passed on OpenShift yet. The tests run " + (image.checks.securityProfile ? "" : "under restricted pod security ") + "on a test cluster, which approximates it." : null,
    !image.checks.functional ? "It has no test of what it does, only that it starts and answers." : null,
    image.redhat.status !== "listed" ? "It is not certified by Red Hat." : null,
    rel && rel.provenance !== "verified" ? "The newest release's build provenance did not verify when this page was generated." : null,
  ].filter(Boolean);
  return [
    el("section", { class: "card" },
      el("h2", {}, "What every release of this image is put through"),
      el("ul", { class: "plain" }, checks.map(([title, detail]) => el("li", {}, tick(20),
        el("div", { class: "grow" }, el("div", { class: "strong" }, title), el("div", { class: "pre-line soft", style: "font-size:14px" }, detail)))))),
    known.length ? el("section", { class: "card warn" },
      el("h2", {}, "Known vulnerabilities in the newest release"),
      el("ul", { class: "dots" }, known.map((k) => el("li", {}, k)))) : null,
    // Only when there is a gap: an empty warning box reads as a broken page.
    gaps.length ? el("section", { class: "card warn" },
      el("h2", {}, "What was not checked"),
      el("ul", { class: "dots" }, gaps.map((g) => el("li", {}, g)))) : null,
  ].filter(Boolean);
}

function containerTab(image, details, data) {
  const c = details.container;
  const fact = (name, value, mono) => (value === null || value === undefined || value === "" ? null
    : el("div", {}, el("dt", {}, name), el("dd", { class: mono ? "mono wrap-any" : null }, value)));
  const labels = c ? Object.entries(c.labels).sort(([a], [b]) => a.localeCompare(b)) : [];
  return [
    el("section", { class: "card" },
      el("h2", {}, "Container details"),
      c ? null : para("The container's configuration could not be read from the registry when this page was generated."),
      el("dl", { class: "facts two" },
        c ? fact("Architecture", c.os + "/" + c.architecture) : null,
        c ? fact("Compressed size", megabytes(c.size) + " in " + plural(c.layers, "layer", "layers")) : null,
        c ? fact("Built", when(c.created)) : null,
        c ? fact("Runs as", "UID " + c.user + " (any UID in group 0 also works)") : null,
        c ? fact("Entrypoint", c.entrypoint.join(" "), true) : null,
        c && c.command.length ? fact("Default command", c.command.join(" "), true) : null,
        c && c.ports.length ? fact("Ports", c.ports.join(", "), true) : null,
        c && c.workdir ? fact("Working directory", c.workdir, true) : null,
        fact("Base image", el("span", {}, image.base.image, el("div", { class: "mono wrap-any small" }, image.base.digest))),
        fact("Toolchain", image.toolchain),
        fact("Licence", image.upstream.license),
        isPrivate(image) ? fact("Registry", PRIVATE_NOTE) : fact("Registry", image.repository, true),
        image.redhat.address ? fact("Red Hat's address", image.redhat.address, true) : null)),
    el("section", { class: "card" },
      el("h2", {}, "Source"),
      el("dl", { class: "facts two" },
        fact("Upstream", el("span", {}, el("a", { href: image.upstream.repo }, upstreamName(image)), ", tag " + image.upstream.version)),
        fact("Pinned commit", image.upstream.commit, true)),
      el("a", { href: data.source + "/tree/main/images/" + image.name }, "How it is built: the image's files")),
    labels.length ? el("section", { class: "card" },
      el("h2", {}, "Labels"),
      table(["Label", "Value"], labels.map(([k, v]) => el("tr", {}, el("td", { class: "mono" }, k), el("td", { class: "wrap-any" }, v))))) : null,
  ];
}

function tagsTab(image) {
  const tbody = el("tbody", {});
  const note = el("p", { class: "quiet", hidden: true }, "No release matches.");
  function draw(q) {
    const rows = image.releases.filter((r) => q === "" || r.tag.toLowerCase().includes(q) || r.digest.includes(q));
    note.hidden = rows.length > 0;
    tbody.replaceChildren(...rows.map((r) => el("tr", {},
      el("td", { class: "mono nowrap" }, el("a", { href: "#release-" + r.tag, "aria-label": "What changed in " + r.tag }, r.tag)),
      el("td", {}, el("span", { class: "mono wrap-any" }, r.digest), " ", copyButton(isPrivate(image) ? r.digest : image.repository + "@" + r.digest, "Copy the " + (isPrivate(image) ? "digest" : "reference") + " of " + r.tag, true)),
      el("td", {}, r.provenance === "verified" ? ok("Verified") : r.provenance === "none" ? el("span", { class: "bad" }, "Not signed") : el("span", { class: "quiet" }, "Could not be read")))));
  }
  draw("");
  return [el("section", { class: "card" },
    el("h2", {}, "Tags"),
    para("A tag is the upstream version, a dash, and our release number. The number goes up each time we rebuild the same upstream version, and starts again at 1 with a new one. A release is never changed or removed. One without verified provenance was pushed but not signed; use a newer one. Select a tag to see what changed in it against the release before."),
    image.releases.length === 0 ? para("No release could be read from the registry.") : [
      el("div", { class: "search" }, el("label", { for: "tag-q" }, "Search tags"), el("input", { id: "tag-q", type: "search", placeholder: "Tag or digest", oninput: (e) => draw(e.target.value.trim().toLowerCase()) })),
      el("div", { class: "table-box" }, el("table", {}, el("thead", {}, el("tr", {}, ["Release", "Digest", "Build provenance"].map((h) => el("th", { scope: "col" }, h)))), tbody)),
      note,
    ])];
}

// What changed in one release against the one before it (S.1 extension), from
// details.changes (scripts/site-data.sh): the release's labels and the
// repository's history between the commits that built the two. Nothing here is
// inferred: what could not be read says so.
function releaseView(image, details, data, tag) {
  const back = el("a", { href: "#tags" }, "All releases");
  const c = ((details && details.changes) || []).find((x) => x.tag === tag);
  if (!c) return [el("section", { class: "card" }, el("h2", { id: "release-title", tabindex: "-1" }, "Release " + tag), para("This release is not in the data the site was generated from."), back)];
  const commitLink = (sha) => el("a", { href: data.source + "/commit/" + sha, class: "mono" }, sha.slice(0, 12));
  const fact = (name, value) => value === null || value === undefined ? null : el("div", {}, el("dt", {}, name), el("dd", {}, value));
  const l = c.labels || {};
  const d = c.diff;
  const list = (title, items, mono) => items && items.length ? el("li", {}, title + ": ", items.map((x, i) => [i ? ", " : "", el("span", { class: mono ? "mono" : null }, x)])) : null;
  const unread = (title, items) => items === null ? el("li", { class: "quiet" }, title + ": could not be read at one of the two commits.") : null;
  const changes = d ? [
    d.upstream ? el("li", {}, "Upstream: " + (d.upstream.from.version || "unknown") + " → " + (d.upstream.to.version || "unknown") + " (commit " + (d.upstream.from.commit || "unknown").slice(0, 12) + " → " + (d.upstream.to.commit || "unknown").slice(0, 12) + ")") : null,
    d.base ? el("li", {}, "Base image " + (l.baseName || "") + ": ", el("span", { class: "mono wrap-any" }, (d.base.from || "unknown") + " → " + (d.base.to || "unknown"))) : null,
    list("Vulnerabilities fixed by a new deviation", d.fixesAdded, true), list("Deviation fixes dropped", d.fixesRemoved, true),
    list("Dependency bumps added", d.bumpsAdded), list("Dependency bumps dropped", d.bumpsRemoved),
    unread("Deviations", d.fixesAdded),
    d.patches.length ? el("li", {}, "Patches: ", d.patches.map((p, i) => [i ? ", " : "", p.status + " ", el("span", { class: "mono" }, p.file.split("/").pop())])) : null,
    list("CVE exceptions added", d.exceptionsAdded, true), list("CVE exceptions removed", d.exceptionsRemoved, true),
    unread("CVE exceptions", d.exceptionsAdded),
  ].filter(Boolean) : [];
  const provenance = c.provenance === "verified" ? ok("Verified")
    : c.provenance === "none" ? el("span", { class: "bad" }, "No verified build provenance was found for this digest")
      : el("span", { class: "quiet" }, "Could not be read");
  return [el("section", { class: "card" },
    el("h2", { id: "release-title", tabindex: "-1" }, "Release " + c.tag),
    el("p", {}, back),
    el("dl", { class: "facts two" },
      fact("Digest", el("span", { class: "mono wrap-any" }, c.digest)),
      fact("Compared with", c.previous ? el("a", { href: "#release-" + c.previous, class: "mono" }, c.previous) : "–"),
      fact("Built from", l.revision ? commitLink(l.revision) : "Unknown: no revision label"),
      fact("Upstream", l.upstreamVersion ? l.upstreamVersion + (l.upstreamCommit ? " at " + l.upstreamCommit.slice(0, 12) : "") : "Unknown"),
      fact("Base image digest", l.baseDigest ? el("span", { class: "mono wrap-any" }, l.baseDigest) : "Unknown"),
      fact("Build provenance", provenance),
      fact("Publish run", c.publishRun ? el("a", { href: c.publishRun }, "The run that published it") : el("span", { class: "quiet" }, image.tests && image.tests.status === "unknown" ? "Unknown: the test history could not be read" : "None recorded in the test history the site reads (the last 90 days)")))),
  el("section", { class: "card" },
    el("h2", {}, c.previous ? "What changed since " + c.previous : "What changed"),
    c.status === "first" ? para(c.why)
      : c.status !== "compared" ? para("What changed could not be worked out. " + c.why)
        : !d.inputsChanged ? [el("p", {}, ok("Rebuilt, no change to the image's inputs.")), para("Nothing changed between the two commits in: " + d.paths.join(", ") + ".")]
          : [changes.length ? el("ul", { class: "dots" }, changes) : para("No change to the upstream version, the base image, the deviations, the patches or the CVE exceptions."),
            el("p", { class: "soft" }, "Files changed in the image's inputs: ", d.files.map((f, i) => [i ? ", " : "", el("span", { class: "mono" }, f)])),
            el("h3", {}, "Commits on main in between"),
            d.commits.length ? el("ul", { class: "dots" }, d.commits.map((m) => el("li", {}, commitLink(m.sha), " ", m.title,
              m.pr ? [" (", el("a", { href: data.source + "/pull/" + m.pr }, "#" + m.pr), ")"] : null)))
              : para("None on main's first-parent history."),
            el("p", {}, el("a", { href: d.compare }, "Compare the two commits on GitHub"))])];
}

function sbomTab(image, details) {
  const sbom = details.sbom;
  if (sbom.status !== "verified") {
    return [el("section", { class: "card" }, el("h2", {}, "SBOM"),
      para(sbom.status === "none" ? "No signed SBOM could be verified for the newest release." : "The SBOM could not be read when this page was generated."))];
  }
  const packages = sbom.packages || [];
  const types = Array.from(new Set(packages.map((x) => x.t))).sort();
  const state = { q: "", type: "" };
  const tbody = el("tbody", {});
  const count = el("p", { class: "small" });
  function draw() {
    const rows = packages.filter((x) => (state.type === "" || x.t === state.type) && (state.q === "" || x.n.toLowerCase().includes(state.q) || x.v.toLowerCase().includes(state.q)));
    count.textContent = (rows.length === packages.length ? plural(packages.length, "package", "packages") : rows.length + " of " + plural(packages.length, "package", "packages")) +
      (rows.length > MAX_ROWS ? ". The first " + MAX_ROWS + " are shown; search to narrow." : "");
    tbody.replaceChildren(...rows.slice(0, MAX_ROWS).map((x) => el("tr", {},
      el("td", { class: "mono wrap-any" }, x.n), el("td", { class: "mono wrap-any" }, x.v || "–"), el("td", {}, x.t), el("td", { class: "wrap-any" }, x.l || "–"))));
  }
  draw();
  const file = (kind) => sbom.files.find((f) => f.kind === kind);
  const download = (kind, label) => (file(kind) ? el("a", { class: "button", href: file(kind).file, download: true }, label) : null);
  return [el("section", { class: "card" },
    el("div", { class: "row" }, el("h2", {}, "SBOM"),
      el("div", { class: "chips" }, download("image", "Download SPDX: the image"), download("dependencies", "Download SPDX: build inputs"))),
    para("What is in the newest release, from the SBOM that the pipeline signed and attached to the image. Its signature was verified when this page was generated. The second file lists what the build was given: every dependency fetched before the network was switched off."),
    file("image") ? el("p", { class: "small" }, "Made by " + file("image").tool + ".") : null,
    el("div", { class: "tools" },
      el("div", { class: "search" }, el("label", { for: "sbom-q" }, "Search"), el("input", { id: "sbom-q", type: "search", placeholder: "Package or version", oninput: (e) => { state.q = e.target.value.trim().toLowerCase(); draw(); } })),
      el("div", { class: "search" }, el("label", { for: "sbom-t" }, "Type"),
        el("select", { id: "sbom-t", onchange: (e) => { state.type = e.target.value; draw(); } }, el("option", { value: "" }, "All types"), types.map((t) => el("option", { value: t }, t))))),
    count,
    el("div", { class: "table-box" }, el("table", {}, el("thead", {}, el("tr", {}, ["Package", "Version", "Type", "Licence"].map((h) => el("th", { scope: "col" }, h)))), tbody)))];
}

function verifyTab(image, details, rel, ref) {
  const line = (good, unknown, yes, no, dunno) => el("li", {}, good ? tick(20) : el("span", { class: "dash", "aria-hidden": "true" }, "–"),
    el("div", { class: "grow" }, good ? yes : unknown ? dunno : no));
  return [el("section", { class: "card" },
    el("h2", {}, "Verify build"),
    para("Checked for the newest release when this page was generated:"),
    el("ul", { class: "plain" },
      line(details.signature === "verified", details.signature === "unknown", "Its signature verifies: signed by this repository's pipeline, from the main branch.", "Its signature did not verify.", "Its signature could not be checked."),
      line(details.sbom.status === "verified", details.sbom.status === "unknown", "Its SBOM attestations verify, signed the same way.", "No SBOM attestation verified.", "Its SBOM attestations could not be checked."),
      line(rel && rel.provenance === "verified", !rel || rel.provenance === "unknown", "Its build provenance verifies: which workflow run built it, from which commit.", "Its build provenance did not verify.", "Its build provenance could not be checked.")),
    ref ? [
      el("h3", {}, "Check it yourself"),
      para("You do not have to take this page's word. cosign 3 or newer is needed; cosign 2 reports no signature for these images."),
      el("pre", {}, [
        ...(ref.startsWith("$IMAGE@") ? ["# IMAGE: the address Stakater gave you for this image. Log in to its registry first."] : []),
        "REF=" + ref,
        "# The repository was called certified-images until 2026-12-01; older releases carry that name.",
        "ID='^https://github.com/stakater/(hardened|certified)-images/\\.github/workflows/build-certify\\.yaml@refs/heads/main$'",
        "ISSUER=https://token.actions.githubusercontent.com",
        "",
        "cosign verify \"$REF\" --certificate-identity-regexp \"$ID\" --certificate-oidc-issuer \"$ISSUER\"",
        "cosign verify-attestation --type spdxjson \"$REF\" --certificate-identity-regexp \"$ID\" --certificate-oidc-issuer \"$ISSUER\"",
        "# What was tested (releases published since 2026-11-29):",
        "cosign verify-attestation --type https://in-toto.io/attestation/test-result/v0.1 \"$REF\" --certificate-identity-regexp \"$ID\" --certificate-oidc-issuer \"$ISSUER\"",
        "# Build provenance. For a release signed before 2026-12-01, use certified-images in both places:",
        "gh attestation verify \"oci://$REF\" --repo stakater/hardened-images \\",
        "  --signer-workflow " + SIGNER,
      ].join("\n")),
    ] : null)];
}

function cveTab(image, details, data, ref) {
  const scan = details.scan;
  const scanned = scan.status === "scanned";
  const findings = scanned ? scan.findings : [];
  const state = { q: "", severity: "", fixable: false };
  const tbody = el("tbody", {});
  const count = el("p", { class: "small" });
  function draw() {
    const rows = findings.filter((f) => (state.severity === "" || f.severity === state.severity) && (!state.fixable || f.fixed !== "") &&
      (state.q === "" || f.id.toLowerCase().includes(state.q) || f.pkg.toLowerCase().includes(state.q)));
    count.textContent = rows.length + " of " + plural(findings.length, "finding", "findings") + (rows.length > MAX_ROWS ? ". The first " + MAX_ROWS + " are shown." : "");
    tbody.replaceChildren(...rows.slice(0, MAX_ROWS).map((f) => el("tr", {},
      el("td", { class: "mono nowrap" }, f.id, (f.aliases || []).map((a) => el("div", { class: "sub" }, a))),
      el("td", {}, el("span", { class: "sev sev-" + f.severity.toLowerCase() }, f.severity.toLowerCase())),
      el("td", { class: "mono wrap-any" }, f.pkg, el("div", { class: "sub" }, f.kind)),
      el("td", { class: "mono wrap-any" }, f.installed),
      el("td", { class: "mono wrap-any" }, f.fixed || el("span", { class: "quiet" }, "no fix yet"),
        // Both found it and only one knows a fix: the disagreement that the gate settles by failing.
        f.fixed && (f.by || []).length > 1 && (f.fixableBy || []).length === 1 ? el("div", { class: "sub" }, "a fix according to " + f.fixableBy[0] + " only") : null),
      el("td", { class: "nowrap" }, foundBy(f)),
      el("td", { class: "wrap-any", style: "font-size:13px" }, f.title))));
  }
  if (scanned) draw();
  const n = fixes(image).length;
  const exceptions = image.exceptions || [];
  const vex = data.source + "/blob/" + (/^[0-9a-f]{40}$/.test(data.commit) ? data.commit : "main") + "/images/" + encodeURIComponent(image.name) + "/vex.openvex.json";
  const status = { affected: "Affected: temporary exception", under_investigation: "Under investigation: temporary exception", not_affected: "Not affected" };
  return [
    el("section", { class: "card" },
      el("h2", {}, "Current scan"),
      scanned ? [
        para("Scanned with " + scan.scanner + " on " + when(scan.scannedAt) + ". " + MERGE_RULE + " This counts every severity, including vulnerabilities in the base image that have no fix available yet."),
        missing(scan) ? el("p", { class: "strong" }, missing(scan) + ". What is shown is what the other scan found; it is not the result the build gate would give.") : null,
        scan.byScanner ? para("Counted by each scanner alone, at its own severities: " + Object.keys(scan.byScanner).map((n) => n + " " + scan.byScanner[n].total + " (" + scan.byScanner[n].fixableCriticalHigh + " fixable critical or high)").join(", ") + ".") : null,
        el("div", { class: "chips" }, SEVERITIES.filter((s) => scan.bySeverity[s]).map((s) => el("span", { class: "sev big sev-" + s.toLowerCase() }, scan.bySeverity[s] + " " + s.toLowerCase()))),
        para("Fixable, critical or high: ", el("strong", {}, String(scan.fixableCriticalHigh)), ". That is the line the build gate holds: a release with one of those is not published" + (temporary(image).length ? ", unless a named owner accepted it with a date (the exceptions below)" : "") + ". The daily re-scan opens an issue when a published release crosses it."),
      ] : para(notScannedText(scan)),
      image.findings.status === "open" ? para("The daily re-scan has an open finding: ", el("a", { href: image.findings.url }, "see the issue"), ".") : null),
    exceptions.length ? el("section", { class: "card" + (temporary(image).length ? " warn" : "") },
      el("h2", {}, "Exceptions"),
      exceptionNotes(image).map((note) => el("p", { class: "strong" }, note + ".")),
      para("An exception is a statement in ", el("a", { href: vex }, "this image's VEX file"), ". A temporary one is a vulnerability the release ships with: a named owner accepted it until the date shown, and the image cannot be built again once that date has passed. \"Not affected\" means the vulnerable code is not in the image or cannot be reached in it."),
      table(["Vulnerability", "Severity", "Status", "Until", "Owner", "Reason, or what is being done"], exceptions.map((x) => el("tr", {},
        el("td", { class: "mono nowrap" }, x.vulnerability),
        el("td", {}, x.severity ? el("span", { class: "sev sev-" + x.severity.toLowerCase() }, x.severity.toLowerCase()) : el("span", { class: "quiet" }, "not in the current scan")),
        el("td", {}, status[x.status] || x.status),
        el("td", { class: "nowrap" }, x.temporary ? (x.expires ? day(x.expires) : "no date") + (ranOut(image).includes(x) ? " (run out)" : "") : "–"),
        el("td", {}, x.ownerNamed ? "Named in the VEX file" : el("span", { class: "bad" }, "Not named")),
        el("td", { class: "wrap-any", style: "font-size:13px" }, x.statement || "–"))), "wide")) : null,
    el("section", { class: "card" },
      el("h2", {}, "Patched ahead of upstream"),
      image.deviations.length === 0
        ? para("This image is built from upstream's release as it is: no dependency needed patching to pass the CVE gate.")
        : [para("Upstream's release carried " + plural(n, "finding", "findings") + " that this image fixes by using newer versions of its dependencies. Nothing else in the source is changed."),
          table(["Dependency", "Fixes", "Offered upstream"], image.deviations.map((d) => el("tr", {},
            el("td", { class: "mono" }, d.bumps.map((b) => el("div", {}, b))),
            el("td", { class: "mono" }, d.fixes.map((f) => el("div", {}, f))),
            el("td", {}, /^https?:/.test(d.upstreamPR || "") ? el("a", { href: d.upstreamPR }, "Pull request")
              : /none yet/i.test(d.upstreamPR || "") ? el("span", { class: "bad" }, "Not yet") : el("span", { class: "quiet" }, d.upstreamPR || "–")))))]),
    scanned && findings.length ? el("section", { class: "card" },
      el("h2", {}, "Findings"),
      el("div", { class: "tools" },
        el("div", { class: "search" }, el("label", { for: "cve-q" }, "Search"), el("input", { id: "cve-q", type: "search", placeholder: "CVE or package", oninput: (e) => { state.q = e.target.value.trim().toLowerCase(); draw(); } })),
        el("div", { class: "search" }, el("label", { for: "cve-s" }, "Severity"),
          el("select", { id: "cve-s", onchange: (e) => { state.severity = e.target.value; draw(); } }, el("option", { value: "" }, "All"), SEVERITIES.filter((s) => scan.bySeverity[s]).map((s) => el("option", { value: s }, s.toLowerCase())))),
        el("label", { class: "check" }, el("input", { type: "checkbox", onchange: (e) => { state.fixable = e.target.checked; draw(); } }), "Only with a fix available")),
      count,
      el("div", { class: "table-box" }, el("table", { class: "wide" }, el("thead", {}, el("tr", {}, ["Finding", "Severity", "Package", "Installed", "Fixed in", "Found by", "About"].map((h) => el("th", { scope: "col" }, h)))), tbody))) : null,
    el("section", { class: "card" },
      el("h2", {}, "Scan it yourself, or report a problem"),
      // The build gate's two commands (scripts/scan-image.sh), on the registry's copy instead of a saved archive.
      ref ? [el("pre", {}, "trivy image --scanners vuln --ignore-unfixed --severity CRITICAL,HIGH --exit-code 2 " + ref + "\n" + "grype registry:" + ref + " --only-fixed --fail-on high"),
        para((ref.startsWith("$IMAGE@") ? "IMAGE is the address Stakater gave you for this image; log in to its registry first. " : "") + "These are the build gate's two commands. trivy lists the fixable critical and high findings; grype lists every fixable finding and fails from high upwards. The gate fails if either fails. Leave out --ignore-unfixed, --severity and --only-fixed to see every finding, as this page counts them."
          + (exceptions.length ? " The gate also gives both scanners this image's VEX file (--vex) and sets its temporary exceptions aside." : "")
          + (scanned ? (scan.scanners || []).filter((s) => s.state === "no-os").map((s) => " " + s.name + " does not read the operating system packages of this image's base, so it reports none of their vulnerabilities.").join("") : "")
          + (scan.grypeSources !== undefined ? " For the sources compiled into this image the gate also gives grype the list the image carries: grype sbom:/usr/share/" + image.name + "/sources.spdx.json, on a copy of that file." : ""))] : null,
      para("Found something we missed? ", el("a", { href: data.source + "/security/advisories/new" }, "Report a vulnerability privately"), " or ", el("a", { href: data.source + "/issues/new" }, "open an issue"), ".")),
  ];
}

// ------------------------------------------------------------- test history
// T.2 step 6: every recorded publish and daily re-test run (branch
// test-history), with the platform it ran on. Copied from TestGrid: a table of
// runs, and a grid of checks by run.
const iso = (ts) => (typeof ts === "number" ? new Date(ts * 1000).toISOString() : "");

function platformText(p) {
  if (!p || !p.platform || p.platform === "unknown") return "unknown";
  const k8s = p["kubernetes-version"] ? "Kubernetes " + p["kubernetes-version"] : "Kubernetes version unknown";
  const arch = p.arch && p.arch !== "unknown" ? ", " + p.arch : "";
  if (p.platform === "openshift") return "OpenShift " + (p["openshift-version"] || "version unknown") + " (" + k8s + arch + ")";
  if (p.platform === "kind") return "kind " + (p["kind-version"] || "") + ", " + k8s + arch;
  return k8s + arch;
}

function lastTested(image) {
  const t = image.tests;
  if (!t || t.status === "unknown") return "unknown";
  if (t.status === "none") return "not recorded yet";
  return day(iso(t.last.timestamp)) + (t.last.passed ? "" : " (failed)");
}

function testsTab(image, details) {
  const t = image.tests || { status: "unknown" };
  const runs = (details && details.history) || [];
  if (t.status === "unknown") {
    return [el("section", { class: "card" }, el("h2", {}, "Test history"),
      para("The test history could not be read when this page was generated. That is not a passing result."))];
  }
  if (t.status === "none" || runs.length === 0) {
    return [el("section", { class: "card" }, el("h2", {}, "Test history"),
      para("No test run of this image has been recorded yet. Runs are recorded when a release is published and every day when the newest release is tested again."))];
  }
  const l = t.last;
  const summary = el("section", { class: "card" },
    el("h2", {}, "Test history"),
    el("p", {}, l.passed ? ok("Passed") : el("span", { class: "bad" }, "Failed"),
      " when last tested, " + when(iso(l.timestamp)) + " (" + (l.trigger === "retest" ? "daily re-test" : "publish") + "), on " + platformText(l.platform) + ": " +
      l.passedCases + " of " + plural(l.totalCases, "check", "checks") + " passed."),
    para("In the last 30 days: " + plural(t.runs30, "run", "runs") + ", " + plural(t.failures30, "failure", "failures") + ". " +
      "Every run is kept on the repository's test-history branch."));

  // Runs are numbered newest first, here and in the grid's column headers.
  const num = (i) => "#" + (i + 1);
  const why = (r) => (r.trigger === "retest" ? "Daily re-test" : "Publish");
  const rows = runs.map((r, i) => el("tr", {},
    el("td", { class: "mono" }, num(i)),
    el("td", {}, when(iso(r.timestamp))),
    el("td", { class: "mono" }, r.tag || r.ref.split("@").pop().slice(0, 19)),
    el("td", {}, why(r)),
    el("td", {}, platformText(r.platform)),
    el("td", {}, r.passed ? ok("Passed") : el("span", { class: "bad" }, "Failed")),
    el("td", {}, (r.cases || []).filter((c) => c.result === "passed").length + " / " + (r.cases || []).length),
    el("td", {}, r.url ? el("a", { href: r.url }, "Run") : "–")));
  const runsCard = el("section", { class: "card" }, el("h3", {}, "Runs"),
    table(["Run", "When (UTC)", "Release", "Why", "Platform", "Result", "Checks", "Log"], rows));

  // The grid: checks down, the last 30 runs across, newest on the left.
  // scripts/site-data.sh builds it (historyGrid): which check is which across
  // runs, and why a run has no result for a check. This only draws it.
  const recent = runs.slice(0, 30);
  const checks = (details && details.historyGrid) || [];
  const platform = (p) => ({ openshift: "OpenShift", kind: "kind" })[p && p.platform] || "unknown";
  const SYMBOL = { passed: ["pass", "✓", "passed"], failed: ["fail", "✗", "failed"], "not reached": ["skip", "–"], "not run": ["none", "·"] };
  const cell = (c, i) => {
    const v = SYMBOL[c.result] || ["none", "?", c.result];
    const text = c.why || v[2];
    return el("td", { class: "hcell " + v[0], title: num(i) + ", " + when(iso(recent[i].timestamp)) + ": " + text, "aria-label": text }, v[1]);
  };
  const head = (r, i) => el("th", { scope: "col", class: "hcol", title: num(i) + " · " + when(iso(r.timestamp)) + " · " + why(r) + " · " + platformText(r.platform) },
    el("div", {}, num(i)),
    el("div", {}, day(iso(r.timestamp)).slice(5)),
    el("div", { class: "quiet" }, iso(r.timestamp).slice(11, 16)),
    el("div", { class: "pbadge p-" + platform(r.platform).toLowerCase() }, platform(r.platform)),
    el("div", { class: "quiet" }, r.trigger === "retest" ? "re-test" : "publish"));
  const grid = el("section", { class: "card" }, el("h3", {}, "Checks by run"),
    para("Each column is a run, newest first, numbered as in the table of runs, with its day and time (UTC), the platform it ran on and why it ran. Each row is a check, numbered."),
    el("div", { class: "table-box" }, el("table", { class: "history" },
      el("thead", {}, el("tr", {}, el("th", { scope: "col", class: "hnum" }, "#"), el("th", { scope: "col" }, "Check"), recent.map(head))),
      el("tbody", {}, checks.map((row, j) => el("tr", {},
        el("td", { class: "hnum" }, String(j + 1)), el("th", { scope: "row" }, row.name), row.cells.map(cell)))))),
    el("h4", {}, "Legend"),
    table(["Symbol", "Meaning"], [
      ["pass", "✓", "Passed"],
      ["fail", "✗", "Failed"],
      ["skip", "–", "Not reached: the run stopped at an earlier failed check"],
      ["none", "·", "Not run: the check does not run on that platform or in that kind of run, was added after that run, or was not recorded. Hover the cell for which"],
    ].map(([cls, sym, text]) => el("tr", {}, el("td", { class: "legend" }, el("span", { class: "hcell " + cls }, sym)), el("td", {}, text)))));
  return [summary, runsCard, grid];
}

function renderImage(data, details, name, root, foot, crumb) {
  const image = data.images.find((i) => i.name === name);
  if (!image) {
    root.replaceChildren(el("div", { class: "error" }, "There is no image called \"" + name + "\". ", el("a", { href: "index.html" }, "See all images.")));
    return;
  }
  document.title = image.name + " · Stakater Hardened Artifacts";
  crumb.textContent = image.name;
  // The product this image is part of (story S.2): its static page, in the breadcrumb.
  const product = (data.products || []).find((p) => (p.images || []).includes(image.name));
  if (product && crumb.parentNode) {
    crumb.parentNode.insertBefore(el("a", { href: "products/" + encodeURIComponent(product.id) + "/" }, product.name), crumb);
    crumb.parentNode.insertBefore(el("span", { "aria-hidden": "true" }, "/"), crumb);
  }
  const rel = latest(image);
  // The address to pull, for a public image only. The commands to verify or
  // scan a private one use $IMAGE: the address a customer was given.
  const ref = rel && !isPrivate(image) ? image.repository + "@" + rel.digest : null;
  const cmdRef = rel ? (isPrivate(image) ? "$IMAGE@" + rel.digest : ref) : null;
  const scan = image.scan && image.scan.status === "scanned" ? image.scan : null;

  const tabs = [
    ["overview", "Overview", () => overviewTab(image, rel)],
    ["container", "Container details", () => containerTab(image, details, data)],
    ["tags", "Tags", () => tagsTab(image)],
    ["sbom", "SBOM", () => sbomTab(image, details)],
    ["tests", "Tests", () => testsTab(image, details)],
    ["verify", "Verify build", () => verifyTab(image, details, rel, cmdRef)],
    ["cves", "CVEs", () => cveTab(image, details, data, cmdRef)],
  ];
  const panel = el("div", { class: "stack", role: "tabpanel", id: "panel", tabindex: "0" });
  const tablist = el("div", { class: "tabs", role: "tablist", "aria-label": "Sections of this image" });
  function show(id, focus) {
    // #release-<tag>: one release's changes, shown under the Tags tab.
    const release = id.startsWith("release-") ? decodeURIComponent(id.slice("release-".length)) : null;
    const current = release !== null ? tabs.find(([key]) => key === "tags") : tabs.find(([key]) => key === id) || tabs[0];
    const go = (key) => { history.replaceState(null, "", "#" + key); show(key, true); };
    tablist.replaceChildren(...tabs.map(([key, label], i) => el("button", {
      type: "button", role: "tab", id: "tab-" + key, "aria-selected": String(key === current[0]), "aria-controls": "panel",
      tabindex: key === current[0] ? "0" : "-1",
      onclick: () => go(key),
      onkeydown: (e) => {
        if (e.key === "ArrowRight") go(tabs[(i + 1) % tabs.length][0]);
        if (e.key === "ArrowLeft") go(tabs[(i + tabs.length - 1) % tabs.length][0]);
      },
    }, label)));
    panel.setAttribute("aria-labelledby", "tab-" + current[0]);
    panel.replaceChildren(...(release !== null ? releaseView(image, details, data, release) : current[2]()).flat(Infinity).filter(Boolean));
    if (release !== null && location.hash) document.getElementById("release-title").focus();
    else if (focus) document.getElementById("tab-" + current[0]).focus();
  }
  const fromHash = () => (location.hash || "#overview").slice(1);

  const cveCard = el("a", { class: "cve-card" + ((scan && scan.fixableCriticalHigh > 0) || temporary(image).length ? " alert" : ""), href: "#cves" },
    scan
      ? [el("div", { class: "cve-count" }, plural(scan.total, "CVE detected", "CVEs detected")),
        clean(scan, image) ? el("div", { class: "strong" }, "None is a fixable critical or high") : scan.fixableCriticalHigh > 0 ? el("div", { class: "strong" }, scan.fixableCriticalHigh + " fixable critical or high") : null,
        missing(scan) ? el("div", { class: "strong" }, missing(scan)) : null,
        exceptionNotes(image).map((note) => el("div", { class: "strong" }, note)),
        el("div", { class: "small" }, scan.scanner + " · last scanned " + when(scan.scannedAt))]
      : [el("div", { class: "cve-count" }, image.scan && image.scan.status === "not-assessed" ? "Not assessed" : "Not scanned"),
        exceptionNotes(image).map((note) => el("div", { class: "strong" }, note)),
        el("div", { class: "small" }, notScannedText(image.scan))]);

  const head = el("section", { class: "stack" },
    el("div", { class: "title" },
      el("h1", {}, image.name),
      rel ? el("span", { class: "mono" }, rel.tag) : null,
      modules(image) > 0 ? el("span", { class: "pill blue" }, "Patched ahead of upstream") : null,
      el("span", { class: image.redhat.status === "listed" ? "pill blue" : "pill" }, redhatText(image))),
    el("p", { class: "lede" }, image.description),
    el("div", { class: "headline" },
      el("dl", { class: "facts grid" },
        el("div", {}, el("dt", {}, "Architecture"), el("dd", {}, image.container ? image.container.architecture : "–")),
        el("div", {}, el("dt", {}, "Stream"), el("dd", {}, el("span", { class: "pill" }, image.upstream.version))),
        el("div", {}, el("dt", {}, "Size"), el("dd", {}, image.container ? megabytes(image.container.size) : "–")),
        el("div", {}, el("dt", {}, "Last built"), el("dd", {}, image.container ? day(image.container.created) : "–")),
        el("div", {}, el("dt", {}, "Last tested"), el("dd", {}, el("a", { href: "#tests" }, lastTested(image)))),
        el("div", {}, el("dt", {}, "Licence"), el("dd", {}, licenceCell(image)))),
      cveCard),
    rel && isPrivate(image)
      ? el("div", { class: "pull" },
        el("div", { class: "hint" }, "Pull with your Stakater credentials, by digest. The digest of the newest release, the same wherever you pull it from:"),
        el("code", {}, rel.digest), copyButton(rel.digest, "Copy the digest to clipboard"),
        el("div", { class: "hint" }, "Tags are <upstream-version>-<release>: ", el("a", { href: CONSUMING_GUIDE }, "settings for your updater"), "."))
      : ref
        ? el("div", { class: "pull" },
          el("div", { class: "hint" }, "Pull by digest. A tag can move; a digest cannot. No login is needed."),
          el("code", {}, ref), copyButton(ref, "Copy image reference to clipboard"),
          el("div", { class: "hint" }, "Tags are <upstream-version>-<release>: ", el("a", { href: CONSUMING_GUIDE }, "settings for your updater"), "."))
        : el("div", { class: "error" }, "No release of this image could be read from the registry when this page was generated."),
    // Red Hat serves the same digest the pipeline published (copied or listed unchanged, ADR-002).
    rel && image.redhat.address
      ? el("div", { class: "pull" },
        el("div", { class: "hint" }, "Or from Red Hat, where it is certified: the same digest. Log in first with a Red Hat account (podman login registry.connect.redhat.com)."),
        el("code", {}, image.redhat.address + "@" + rel.digest), copyButton(image.redhat.address + "@" + rel.digest, "Copy Red Hat image reference to clipboard"))
      : null);

  root.replaceChildren(head, tablist, panel);
  foot.replaceChildren(...footer(data));
  show(fromHash(), false);
  window.addEventListener("hashchange", () => show(fromHash(), false));
}

// ---------------------------------------------------------------- daily
// Story N.2: the daily re-test of every image, from daily.json
// (scripts/site-data.sh). The newest day first, then a grid like TestGrid's:
// images down, the last 30 days across, one cell per platform. A failure shows
// its stage, never the check's text.
const PLATFORMS = [["kind", "kind"], ["openshift", "OpenShift"]];

function renderDaily(daily, data, root, foot) {
  foot.replaceChildren(...footer(data));
  const intro = el("section", { class: "hero" }, el("div", {},
    el("h1", {}, "Daily tests"),
    el("p", { class: "lede" }, "Every day the newest published release of every image is pulled and tested again, without rebuilding, on kind and on an OpenShift cluster: deployed under restricted pod security, or the security profile its page names, with no route to the internet, its functional test run twice, and run once more against an image that does nothing, which must fail.")));
  if (daily.status === "unknown") {
    root.replaceChildren(intro, el("section", { class: "card" }, el("h2", {}, "Results"),
      para("The test history could not be read when this page was generated. That is not a passing result.")));
    return;
  }
  const newest = daily.days.find((d) => d.runs.length > 0);
  const imageLink = (name) => el("a", { href: "image.html?name=" + encodeURIComponent(name) + "#tests" }, name);
  let summary;
  if (!newest) {
    summary = el("section", { class: "card" }, el("h2", {}, "Newest run"), para("No daily re-test was recorded in the last 30 days."));
  } else {
    const notRun = {};
    for (const c of newest.cells) {
      for (const [key, label] of PLATFORMS) {
        if (c[key].result !== "not run") continue;
        const why = label + ": " + c[key].why;
        (notRun[why] = notRun[why] || []).push(c.image);
      }
    }
    const failures = newest.failures.length === 0
      ? el("p", {}, ok("No image failed."))
      : table(["Image", "Platform", "Failed at", "Issue", "Log"], newest.failures.map((f) => el("tr", {},
        el("td", {}, imageLink(f.image)),
        el("td", {}, f.platform === "openshift" ? "OpenShift" : "kind"),
        el("td", {}, el("span", { class: "bad" }, f.stage)),
        el("td", {}, el("a", { href: f.issue }, "Issue")),
        el("td", {}, f.url ? el("a", { href: f.url }, "Run") : "–"))));
    summary = el("section", { class: "card" },
      el("h2", {}, "Newest run: " + newest.date),
      el("dl", { class: "facts two" },
        el("div", {}, el("dt", {}, "Platforms"), el("dd", {}, newest.versions.length ? newest.versions.join(" · ") : "not recorded")),
        PLATFORMS.map(([key, label]) => {
          const n = newest.counts[key];
          return el("div", {}, el("dt", {}, label), el("dd", {}, n.passed + " passed, " + n.failed + " failed, " + n.notRun + " not run"));
        }),
        el("div", {}, el("dt", {}, "Images"), el("dd", {}, String(daily.images.length))),
        el("div", {}, el("dt", {}, "Runs"), el("dd", {}, newest.runs.map((u, i) => [i ? ", " : "", el("a", { href: u }, "#" + u.split("/").pop())])))),
      el("h3", {}, "Failures"), failures,
      Object.keys(notRun).length
        ? [el("h3", {}, "Not run"), table(["Platform and why", "Images"], Object.entries(notRun).map(([why, images]) =>
          el("tr", {}, el("td", {}, why), el("td", {}, images.join(", ")))))]
        : null);
  }

  // The grid: images down, days across (newest on the left), kind then OpenShift.
  const SYMBOL = { passed: ["pass", "✓"], failed: ["fail", "✗"], "not run": ["none", "·"] };
  const cellText = (c) => (c.result === "failed" ? "failed at " + c.stage : c.result === "passed" ? "passed" : "not run: " + c.why);
  const cell = (image, date, label, c) => {
    const [cls, sym] = SYMBOL[c.result] || ["none", "?"];
    const text = image + ", " + date + ", " + label + ": " + cellText(c);
    return el("td", { class: "hcell " + cls, title: text, "aria-label": text },
      c.url ? el("a", { href: c.url, "aria-label": text }, sym) : sym);
  };
  const grid = el("section", { class: "card" }, el("h2", {}, "The last 30 days"),
    para("One row per image, one column per day (UTC), newest on the left; each day has a kind and an OpenShift cell. Hover a cell for what happened; a passed or failed cell links its run."),
    el("div", { class: "table-box" }, el("table", { class: "history daily" },
      el("thead", {},
        el("tr", {}, el("th", { scope: "col", rowspan: "2" }, "Image"),
          daily.days.map((d) => el("th", { scope: "colgroup", colspan: "2", class: "hcol", title: d.date }, d.date.slice(5)))),
        el("tr", {}, daily.days.map(() => PLATFORMS.map(([key, label]) =>
          el("th", { scope: "col", class: "hcol" }, el("span", { class: "pbadge p-" + key, title: label }, key === "openshift" ? "OS" : "k")))))),
      el("tbody", {}, daily.images.map((name, row) => el("tr", {},
        el("th", { scope: "row" }, imageLink(name)),
        daily.days.map((d) => PLATFORMS.map(([key, label]) => cell(name, d.date, label, d.cells[row][key])))))))),
    el("h4", {}, "Legend"),
    table(["Symbol", "Meaning"], [
      ["pass", "✓", "Passed"],
      ["fail", "✗", "Failed: hover for the stage (deploy, functional, second run, control, cleanup, CRD guard, time limit)"],
      ["none", "·", "Not run: waived on that platform (with the reason), or no run was recorded that day"],
      ["badge", "k / OS", "kind / OpenShift"],
    ].map(([cls, sym, text]) => el("tr", {}, el("td", { class: "legend" }, el("span", { class: "hcell " + cls }, sym)), el("td", {}, text)))));
  root.replaceChildren(intro, summary, grid);
}

// ---------------------------------------------------------------- start
async function getJSON(path) {
  const response = await fetch(path, { cache: "no-cache" });
  if (!response.ok) throw new Error(path + ": HTTP " + response.status);
  return response.json();
}

async function main() {
  const root = document.getElementById("app");
  const foot = document.getElementById("foot");
  try {
    const data = await getJSON("catalog.json");
    if (document.body.dataset.page === "image") {
      const name = new URLSearchParams(location.search).get("name") || "";
      const known = data.images.some((i) => i.name === name);
      const details = known ? await getJSON("details/" + encodeURIComponent(name) + ".json") : null;
      renderImage(data, details, name, root, foot, document.getElementById("crumb"));
    } else if (document.body.dataset.page === "daily") {
      renderDaily(await getJSON("daily.json"), data, root, foot);
    } else if (document.body.dataset.page === "charts") {
      renderCharts(data, root, foot);
    } else {
      renderCatalog(data, root, foot);
    }
  } catch (e) {
    root.replaceChildren(el("div", { class: "error" }, "The catalogue data could not be loaded (" + e.message + ")."));
  }
}
main();
