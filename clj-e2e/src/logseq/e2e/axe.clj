(ns logseq.e2e.axe
  "axe-core (the org.webjars.npm/axe-core jar) run in the page: what it finds
  wrong for accessibility in a part of the page."
  (:require [clojure.java.io :as io]
            [jsonista.core :as json]
            [wally.main :as w])
  (:import (com.microsoft.playwright Page$AddScriptTagOptions)))

(def ^:private axe-js "META-INF/resources/webjars/axe-core/4.14.0/axe.min.js")

(def ^:private run-js
  "(selector) => axe.run(selector, {resultTypes: ['violations']})
     .then((r) => JSON.stringify(r.violations.map((v) => ({
       id: v.id,
       impact: v.impact,
       targets: v.nodes.map((n) => n.target.join(' '))}))))")

(defn violations
  "axe's violations in the elements `selector` matches and in what they hold,
  each {:id :impact :targets}."
  [selector]
  (let [page (w/get-page)]
    (when-not (.evaluate page "() => typeof window.axe === 'object'")
      (.addScriptTag page (doto (Page$AddScriptTagOptions.)
                            (.setContent (slurp (io/resource axe-js))))))
    (json/read-value (.evaluate page run-js selector) json/keyword-keys-object-mapper)))
