(ns ^:dev/always logseq.promesa-patch
  "Version guard for Logseq's local patch of funcool/promesa 11.0.678,
  src/promesa-patch/promesa/impl/promise.js. REMOVE ON UPGRADE, together
  with the patched file.

  The patched file `goog.require`s this namespace, so every build that
  compiles the patch compiles this namespace, and `assert-patched-promesa!`
  fails the build unless the resolved funcool/promesa is exactly 11.0.678
  (see logseq/promesa_patch.clj). `^:dev/always` keeps shadow-cljs from
  caching this namespace, so the check runs again on every compile and a
  changed classpath can't reuse a stale pass."
  (:require-macros [logseq.promesa-patch :refer [assert-patched-promesa!]]))

(def resolved-version
  "The funcool/promesa version this build was compiled against. The build
  fails before this is set unless it is the version the patch was made from."
  (assert-patched-promesa!))
