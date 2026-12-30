(ns logseq.tasks.unicode
  (:require ["fs" :as fs]
            ["path" :as path]))

(def samples
  (-> (path/resolve (path/dirname *file*) "../../../../test/fixtures/unicode.json")
      (fs/readFileSync "utf8")
      js/JSON.parse
      (js->clj :keywordize-keys true)))
