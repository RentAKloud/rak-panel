const page = (name) => () => fetch(`/pages/${name}.json`).then((res) => res.json());

export default [
  { path: "/login", component: page("login"), public: true },
  { path: "/", component: page("websites") },
  { path: "/websites", component: page("websites") },
  { path: "/websites/new", component: page("website-new") },
  { path: "/websites/:domain", component: page("website") },
  { path: "/databases", component: page("databases") },
  { path: "/databases/new", component: page("database-new") },
  { path: "/emails", component: page("emails") },
  { path: "/emails/:domain", component: page("email-domain") },
  { path: "/account", component: page("account") },
  { path: "/users", component: page("users"), admin: true },
  { path: "/users/new", component: page("user-new"), admin: true },
  { path: "404", component: page("404") },
];
