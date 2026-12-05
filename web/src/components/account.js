const box = document.querySelector("#plan-usage");
const a = await sac.api("/account");
const rows = [
  ["Websites", a.sites, a.limit_sites, ""],
  ["Disk space", a.disk_mb, a.limit_disk_mb, " MB"],
  ["Databases", a.dbs, a.limit_dbs, ""],
  ["Mailboxes", a.mailboxes, a.limit_mailboxes, ""],
];
box.querySelector("[data-usage]").innerHTML = rows
  .map(([label, used, max, unit]) => {
    const pct = max ? Math.min(100, Math.round((used / max) * 100)) : 0;
    const color = pct >= 90 ? "progress-error" : pct >= 75 ? "progress-warning" : "progress-primary";
    return `<div>
      <div class="flex justify-between text-sm mb-1">
        <span>${sac.esc(label)}</span>
        <span class="opacity-70">${used}${unit} / ${max ? max + unit : "unlimited"}</span>
      </div>
      <progress class="progress ${color} w-full" value="${max ? pct : 0}" max="100"></progress>
    </div>`;
  })
  .join("");
box.hidden = false;
