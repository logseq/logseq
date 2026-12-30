(ns logseq.cli.e2e.unicode
  (:require [cheshire.core :as json]
            [logseq.cli.e2e.paths :as paths]))

(def samples
  (json/parse-string (slurp (paths/repo-path "test" "fixtures" "unicode.json")) true))
