# Change and release workflow

- Small, isolated copy, styling, or low-risk fixes can go directly to `main` when authorized.
- Use a feature branch for significant or regression-prone changes, especially changes to authentication, ratings and submission flows, database schema or migrations, moderation, search and catalog behavior, or broad UI workflows.
- Push the branch and review its diff and preview deployment before production.
- Do not merge a significant or regression-prone branch into `main` until Dave has reviewed and approved it.
- If the risk is unclear, explain the impact and recommend a branch before making the production change.
