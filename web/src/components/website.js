const root = document.querySelector("#web-root");
root.innerHTML = `<div class="h-full content-center text-center">
  <span class="loading loading-infinity w-[8rem] text-primary"></span>
</div>`;

const site = await sac.api(`/sites/${encodeURIComponent(sac.params.domain)}`);
const labels = { no: "Off", letsencrypt: "On (Let's Encrypt)", "self-signed": "On (self-signed)" };

root.innerHTML = sac.fill(document.querySelector("template#website").innerHTML, {
  ...site,
  scheme: site.ssl === "no" ? "http" : "https",
  sslLabel: labels[site.ssl] || site.ssl,
  sslAction: site.ssl === "letsencrypt" ? "Renew certificate" : "Get certificate",
});
sac.decorate(root);
