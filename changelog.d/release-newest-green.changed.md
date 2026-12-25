- A release is dispatched (`make release`) instead of merged: it tags the newest `main` commit whose own
  post-merge runs are all green, as it is, and then opens a pull request that moves `main` to the next version
  and folds the released changelog fragments. A pushed tag or a merged version change releases nothing.
  `scripts/release/release.sh` and `bump.sh` are gone. Releases now need a GitHub App (README "Releases").
