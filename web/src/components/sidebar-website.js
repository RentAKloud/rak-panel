const { domain: domain1 } = history.state.params;

async function init1() {
  const root = document.querySelector("#sidebar-website-root");
  // root.innerHTML = `<div class="h-full content-center text-center">
  //   <span class="loading loading-infinity w-[8rem] text-primary"></span>
  // </div>`;

  let template = document.querySelector("template#sidebar").innerHTML;

  template = template.replaceAll("{domain}", domain1);

  root.innerHTML = template;
}

init1();
