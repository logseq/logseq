(ns logseq.promesa-patch-guard-test
  "The version guard of the local promesa patch in src/promesa-patch
  (REMOVE ON UPGRADE, together with the patch). The guard fails the build
  itself when the resolved promesa isn't the version the patch was made
  from; this test shows the guard ran for this build and what it accepted."
  (:require [cljs.test :refer [deftest is]]
            [logseq.promesa-patch :as promesa-patch]))

(deftest guard-checked-the-resolved-promesa-version
  (is (= "11.0.678" promesa-patch/resolved-version)
      "this build compiled the patch against funcool/promesa 11.0.678, the version the patch was made from"))
