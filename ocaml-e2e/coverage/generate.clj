(ns generate
  (:require [babashka.fs :as fs]
            [babashka.process :refer [shell]]
            [clojure.edn :as edn]
            [clojure.string :as str]))

(defn require! [ok message]
  (when-not ok (throw (ex-info message {}))))

(defn output [& args]
  (:out (apply shell {:out :string} args)))

(defn git-paths [ref dir pattern]
  (->> (output "git" "ls-tree" "-r" "--name-only" ref "--" dir)
       str/split-lines
       (filter #(re-find pattern %))))

(defn clj-tests [ref path]
  (let [source (output "git" "show" (str ref ":" path))
        reader (clojure.lang.LineNumberingPushbackReader. (java.io.StringReader. source))
        forms (binding [*read-eval* false]
                (loop [forms []]
                  (let [form (read {:eof ::eof} reader)]
                    (if (= ::eof form) forms (recur (conj forms form))))))
        namespace (some #(when (and (seq? %) (= 'ns (first %))) (str (second %))) forms)
        module (str "test_" (str/replace (fs/file-name path) #"_test\.clj$" ""))]
    (require! namespace (str "Missing namespace in " path))
    (for [form forms
          :when (and (seq? form) (symbol? (first form)) (= "deftest" (name (first form))))
          :let [test-name (second form)]]
      (do
        (require! (symbol? test-name) (str "Expected a literal deftest name in " path))
        {:id (str namespace "/" test-name) :name (str test-name) :ns namespace
         :line (:line (meta form)) :path path :expected (str module "/" test-name)}))))

(defn ocaml-tests [ref paths extractor]
  (fs/with-temp-dir [temp {}]
    (let [files (for [path paths
                      :let [file (str (fs/path temp (fs/file-name path)))]]
                  (do (spit file (output "git" "show" (str ref ":" path))) file))
          reads (apply output "ocaml" extractor files)
          rows (mapv (fn [row]
                       (let [[file line name] (str/split row #"\t" 3)]
                         {:id (str (str/replace file #"\.ml$" "") "/" name)
                          :file file :line line}))
                     (str/split-lines reads))]
      (require! (= (set (map fs/file-name paths)) (set (map :file rows)))
                "Each OCaml test module must have a recognized registration")
      rows)))

(defn index-tests [tests]
  (reduce (fn [index {:keys [id] :as test}]
            (require! (not (contains? index id)) (str "Duplicate test: " id))
            (assoc index id test))
          (sorted-map) tests))

(defn match-tests [legacy current {:keys [moves merges not-applicable lanes]}]
  (let [legacy-ids (set (keys legacy))
        namespaces (set (map :ns (vals legacy)))
        known-selectors (into legacy-ids namespaces)]
    (doseq [id (concat (keys moves) (keys merges) (keys not-applicable))]
      (require! (legacy-ids id) (str "Unknown master test in mapping.edn: " id)))
    (doseq [[lane selectors] lanes, selector selectors]
      (require! (known-selectors selector) (str "Unknown " (name lane) " selector: " selector)))
    (let [rows (for [{:keys [id ns expected] :as test} (vals legacy)
                     :let [move (moves id)
                           merged (merges id)
                           excluded (not-applicable id)
                           exact (when (contains? current expected) expected)
                           selection (for [[lane selectors] lanes
                                           :when (some #{id ns} selectors)]
                                       lane)
                           lane (or (first selection) :shared-core)
                           target (or move merged exact)]]
                 (do
                   (require! (<= (count selection) 1) (str "More than one lane assigned to " id))
                   (require! (<= (count (filter some? [move merged excluded])) 1)
                             (str "Conflicting mapping decisions for " id))
                   (require! (or (nil? exact) (and (nil? move) (nil? excluded)))
                             (str "Obsolete override for exact match " id))
                   (require! (or (nil? target) (contains? current target))
                             (str "Unknown OCaml registration for " id ": " target))
                   (require! (or (nil? excluded) (and (string? excluded) (not (str/blank? excluded))))
                             (str "Missing not-applicable rationale for " id))
                   (assoc test :target (current target) :merged merged :lane lane
                          :status (cond excluded :not-applicable
                                        (nil? target) :missing
                                        (not= lane :shared-core) :intentionally-platform-specific
                                        merged :merged
                                        move :renamed
                                        :else :ported)
                         :note (cond excluded excluded
                                      merged "Combined scenario"
                                      (and move (not= lane :shared-core)) "Renamed or moved registration"))))
          rows (vec rows)]
      (doseq [[id matched] (group-by (comp :id :target) (filter :target rows))]
        (require! (or (and (= 1 (count matched)) (not-any? :merged matched))
                      (and (> (count matched) 1) (every? :merged matched)))
                  (str "Declare all and only the sources for merged registration " id)))
      rows)))

(defn table-row [& entries]
  (str "| " (str/join " | " (map #(str/replace (str %) "|" "\\|") entries)) " |\n"))

(defn ocaml-link [{:keys [id file line]}]
  (str "[\u0060" id "\u0060](../test/" file "#L" line ")"))

(defn render [master target-tree rows current]
  (let [used (into #{} (keep (comp :id :target)) rows)
        unmatched (remove #(used (:id %)) (vals current))
        counts (frequencies (map :status rows))]
    (str "# Master Clojure to OCaml E2E coverage\n\n"
         "Generated by [generate.clj](generate.clj). See [the inventory guide](README.md) for status definitions and refresh commands.\n\n"
         "- Master commit \u0060" master "\u0060\n"
         "- OCaml \u0060ocaml-e2e/test\u0060 Git tree \u0060" target-tree "\u0060\n"
         "- " (count rows) " master declarations across " (count (distinct (map :ns rows))) " namespaces\n"
         "- " (count current) " OCaml registrations across " (count (distinct (map :file (vals current)))) " modules\n"
         "- " (count used) " mapped OCaml registrations and " (count unmatched) " OCaml-only registrations\n\n"
         "| Status | Master declarations |\n| --- | ---: |\n"
         (apply str (for [status [:ported :missing :renamed :merged :not-applicable :intentionally-platform-specific]]
                      (table-row (name status) (get counts status 0))))
         (apply str
                (for [[namespace tests] (sort-by key (group-by :ns rows))
                      :let [url (str "https://github.com/logseq/logseq/blob/" master "/" (:path (first tests)))]]
                  (str "\n## " namespace "\n\n"
                       "| Master test | OCaml registration | Status | Lane | Note |\n"
                       "| --- | --- | --- | --- | --- |\n"
                       (apply str
                              (for [{:keys [name line target status lane note]} tests]
                                (table-row (str "[\u0060" name "\u0060](" url "#L" line ")")
                                           (if target (ocaml-link target) "—")
                                           (clojure.core/name status)
                                           (if (= status :not-applicable) "—" (clojure.core/name lane))
                                           note))))))
         "\n## OCaml-only registrations\n\n"
         (apply str (map #(str "- " (ocaml-link %) "\n") unmatched)))))

(defn main [args]
  (let [[check? args] (if (= "--check" (first args)) [true (rest args)] [false args])
        [flag target] args
        _ (require! (or (empty? args) (and (= flag "--ocaml-ref") (= 2 (count args))))
                    "Usage: generate.clj [--check] [--ocaml-ref REF]")
        dir (fs/parent *file*)
        manifest (edn/read-string (slurp (fs/file dir "mapping.edn")))
        master (str/trim (output "git" "rev-parse" "--verify" (str (:master manifest) "^{commit}")))
        target (str/trim (output "git" "rev-parse" "--verify" (str (or target "HEAD") "^{commit}")))
        tree (str/trim (output "git" "rev-parse" "--verify" (str target ":ocaml-e2e/test")))
        paths (git-paths master "clj-e2e/test" #"\.clj$")
        legacy (index-tests (mapcat #(clj-tests master %) paths))
        current (index-tests (ocaml-tests target (git-paths target "ocaml-e2e/test" #"/test_[^/]+\.ml$")
                                          (str (fs/path dir "ocaml-registrations.ml"))))
        _ (require! (and (seq legacy) (seq current)) "Both test inventories must be nonempty")
        result (render master tree (match-tests legacy current manifest) current)
        file (fs/file dir "inventory.md")]
    (if check?
      (require! (and (fs/exists? file) (= result (slurp file)))
                "Coverage inventory is stale. Regenerate it with the command in coverage/README.md.")
      (spit file result))))

(main *command-line-args*)
