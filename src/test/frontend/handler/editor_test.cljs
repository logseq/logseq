(ns frontend.handler.editor-test
  (:require [clojure.test :refer [async deftest is testing use-fixtures]]
            [datascript.core :as d]
            [frontend.commands :as commands]
            [frontend.components.editor :as editor-component]
            [frontend.db :as db]
            [frontend.db.async :as db-async]
            [frontend.db.model :as model]
            [frontend.handler.assets :as assets-handler]
            [frontend.handler.editor :as editor]
            [frontend.handler.paste :as paste-handler]
            [frontend.handler.route :as route-handler]
            [frontend.modules.outliner.op :as outliner-op]
            [frontend.state :as state]
            [frontend.test.helper :as test-helper]
            [frontend.util :as util]
            [frontend.util.cursor :as cursor]
            [goog.dom :as gdom]
            [logseq.db :as ldb]
            [logseq.outliner.core :as outliner-core]
            [promesa.core :as p]))

(use-fixtures :each {:before test-helper/start-test-db!
                     :after (fn []
                              (state/set-current-repo! nil)
                              (test-helper/destroy-test-db!))})

(deftest extract-nearest-link-from-text-test
  (testing "Page, block and tag links"
    (is (= "page1"
           (editor/extract-nearest-link-from-text "[[page1]] [[page2]]" 0))
        "Finds first page link correctly based on cursor position")

    (is (= "page2"
           (editor/extract-nearest-link-from-text "[[page1]] [[page2]]" 10))
        "Finds second page link correctly based on cursor position")

    (is (= "tag"
           (editor/extract-nearest-link-from-text "#tag [[page1]]" 3))
        "Finds tag correctly")

    (is (= "61e057b9-f799-4532-9258-cfef6ce58370"
           (editor/extract-nearest-link-from-text
            "((61e057b9-f799-4532-9258-cfef6ce58370)) #todo" 5))
        "Finds block correctly"))

  (testing "Url links"
    (is (= "https://github.com/logseq/logseq"
           (editor/extract-nearest-link-from-text
            "https://github.com/logseq/logseq is #awesome :)" 0 editor/url-regex))
        "Finds url correctly")

    (is (not= "https://github.com/logseq/logseq"
              (editor/extract-nearest-link-from-text
               "https://github.com/logseq/logseq is #awesome :)" 0))
        "Doesn't find url if regex not passed")

    (is (= "https://github.com/logseq/logseq"
           (editor/extract-nearest-link-from-text
            "[logseq](https://github.com/logseq/logseq) is #awesome :)" 0 editor/url-regex))
        "Finds url in markdown link correctly"))

  (is (= "https://github.com/logseq/logseq"
         (editor/extract-nearest-link-from-text
          "[[https://github.com/logseq/logseq][logseq]] is #awesome :)" 0 editor/url-regex))
      "Finds url in org link correctly"))

(defn- follow-page-link-result
  [{:keys [page-title existing-page? worker-page?]}]
  (let [events (atom [])
        redirects (atom [])
        worker-page-uuid (random-uuid)
        input-id "edit-block-test"
        input #js {:value (str "Open [[" page-title "]]")}]
    (p/with-redefs [state/get-edit-block (constantly {:block/uuid (random-uuid)})
                    state/get-edit-input-id (constantly input-id)
                    gdom/getElement (fn [id]
                                      (when (= input-id id)
                                        input))
                    cursor/pos (constantly 10)
                    editor/save-current-block! (constantly nil)
                    state/clear-editor-action! (constantly nil)
                    state/clear-edit! (constantly nil)
                    db/get-page (fn [title]
                                  (when (and existing-page? (= page-title title))
                                    {:block/title title
                                     :block/uuid (random-uuid)}))
                    db-async/<get-block (fn [_repo title _opts]
                                          (p/resolved
                                           (when (and worker-page? (= page-title title))
                                             {:block/title title
                                              :block/uuid worker-page-uuid})))
                    state/pub-event! (fn [event]
                                       (swap! events conj event)
                                       (p/resolved nil))
                    route-handler/redirect-to-page! (fn [& args]
                                                      (swap! redirects conj args))]
      (p/let [_ (editor/follow-link-under-cursor!)]
        {:events @events
         :redirects @redirects}))))

(deftest follow-link-under-cursor-opens-existing-page-test
  (async done
    (-> (follow-page-link-result {:page-title "Project"
                                  :existing-page? true})
        (p/then
         (fn [{:keys [events redirects]}]
           (is (empty? events))
           (is (= [["Project"]] redirects))
           (done))))))

(deftest follow-link-under-cursor-creates-missing-page-test
  (async done
    (-> (follow-page-link-result {:page-title "May 15th, 2026"
                                  :existing-page? false})
        (p/then
         (fn [{:keys [events redirects]}]
           (is (= [[:page/create "May 15th, 2026"]] events))
           (is (empty? redirects))
           (done))))))

(deftest follow-link-under-cursor-uses-worker-page-before-creating-test
  (async done
    (-> (follow-page-link-result {:page-title "May 15th, 2026"
                                  :existing-page? false
                                  :worker-page? true})
        (p/then
         (fn [{:keys [events redirects]}]
           (is (empty? events))
           (is (= [["May 15th, 2026"]] redirects))
           (done))))))

(defn- keyup-handler
  "Spied version of editor/keyup-handler"
  [{:keys [value cursor-pos action commands]
    ;; Default to some commands matching which matches default behavior for most
    ;; completion scenarios
    :or {commands [:fake-command]}}]
  ;; Reset editor action in order to test result
  (state/set-editor-action! action)
  ;; Default cursor pos to end of line
  (let [pos (or cursor-pos (count value))
        input #js {:value value}
        command (subs value 1)]
    (with-redefs [editor/get-last-command (constantly command)
                  editor/get-matched-commands (constantly commands)
                  ;; Ignore as none of its behaviors are tested
                  editor/default-case-for-keyup-handler (constantly nil)
                  cursor/pos (constantly pos)]
      ((editor/keyup-handler nil input)
       #js {:key (subs value (dec (count value)))}
       nil))))

(deftest keyup-handler-test
  (testing "Command autocompletion"
    ;; default last matching command is ""
    (keyup-handler {:value "/z"
                    :action :commands
                    :commands []})
    (is (= :commands (state/get-editor-action))
        "Completion stays open if no matches but differs from last success by <= 2 chars")

    (keyup-handler {:value "/zz"
                    :action :commands
                    :commands []})
    (is (= :commands (state/get-editor-action))
        "Completion stays open if no matches but differs from last success by <= 2 chars")

    (keyup-handler {:value "/zzz"
                    :action :commands
                    :commands []})
    (is (= nil (state/get-editor-action))
        "Completion closed if no matches and > 2 chars form last success")

    (keyup-handler {:value "/b"
                    :action :commands
                    :commands [:fake-command]})
    (is (= :commands (state/get-editor-action))
        "Completion stays open if there is a matching command")

    (keyup-handler {:value "/ " :action :commands})
    (is (= nil (state/get-editor-action))
        "Completion closed after a space follows /")

    (keyup-handler {:value "/block " :action :commands})
    (is (= :commands (state/get-editor-action))
        "Completion stays open if space is part of the search term for /"))

  (testing "Tag autocompletion"
    (keyup-handler {:value "foo #b" :action :page-search-hashtag})
    (is (= :page-search-hashtag (state/get-editor-action))
        "Completion stays open for one tag")

    (keyup-handler {:value "text # #bar"
                    :action :page-search-hashtag
                    :cursor-pos 6})
    (is (= :page-search-hashtag (state/get-editor-action))
        "Completion stays open when typing tag before another tag"))
  ;; Reset state
  (state/set-editor-action! nil))

(defn- create-tag-with-alias!
  []
  (test-helper/create-page! "Project Tag" :redirect? false :class? true)
  (test-helper/create-page! "Alias Only" :redirect? false)
  (let [class (db/get-case-page "Project Tag")
        alias (db/get-case-page "Alias Only")]
    (db/transact! test-helper/test-db [{:db/id (:db/id class)
                                        :block/alias #{(:db/id alias)}}])))

(deftest get-matched-classes-includes-class-aliases
  (create-tag-with-alias!)
  (is (= ["Project Tag"]
         (map :block/title (editor/get-matched-classes "Project Tag")))
      "Existing tag title matching still works")
  (is (= ["Alias Only"]
         (map :block/title (editor/get-matched-classes "Alias Only")))
      "Tag aliases stay available as tag completion choices"))

(deftest tag-search-does-not-convert-class-aliases
  (async done
    (create-tag-with-alias!)
    (let [matched-pages (atom nil)]
      (-> (p/with-redefs [db-async/<get-block (fn [_repo _title _opts]
                                                (p/resolved (db/get-page "Alias Only")))]
            (#'editor-component/search-pages "Alias Only" true #(reset! matched-pages %)))
          (.then
           (fn []
             (is (some #(= "Alias Only" (:block/title %)) @matched-pages)
                 "The alias is still selectable from tag completion")
             (is (not-any? :convert-page-to-tag? @matched-pages)
                 "A class alias must not show a redundant Convert action")
             (done)))))))

(defn- default-keyup-result
  [{:keys [value cursor-pos key code action is-processed?]
    :or {code "KeyA"
         is-processed? false}}]
  (let [pos (or cursor-pos (count value))
        input #js {:id "edit-block-test"
                   :value value}
        content (atom nil)
        cursor-pos' (atom nil)
        steps (atom [])]
    (with-redefs [state/get-editor-action (constantly action)
                  state/set-block-content-and-last-pos! (fn [_input-id value' pos']
                                                          (reset! content value')
                                                          (reset! cursor-pos' pos'))
                  state/set-editor-action-data! (constantly nil)
                  state/set-editor-last-pos! (fn [pos']
                                               (reset! cursor-pos' pos'))
                  state/clear-editor-action! (constantly nil)
                  util/get-selected-text (constantly "")
                  cursor/pos (constantly pos)
                  cursor/get-caret-pos (fn [_] {:pos @cursor-pos'})
                  cursor/move-cursor-to (fn [_ pos' & _]
                                          (reset! cursor-pos' pos'))
                  commands/handle-step (fn [step]
                                         (swap! steps conj step))]
      (#'editor/default-case-for-keyup-handler input pos key code is-processed?)
      {:content @content
       :cursor-pos @cursor-pos'
       :steps @steps})))

(deftest default-keyup-handler-normalizes-fullwidth-page-ref-input
  (doseq [[value cursor-pos expected-content expected-pos]
          [["【【" 2 "[[]]" 2]
           ["【【】" 3 "[[]]" 2]
           ["【】【】" 4 "[[]]" 2]
           ["【【】】" 2 "[[]]" 2]
           ;; cursor=1: IME may place cursor early; full pattern must still match
           ["【【】】" 1 "[[]]" 2]
           ["abc【【】】def" 5 "abc[[]]def" 5]
           ["abc【】【】def" 7 "abc[[]]def" 5]]]
    (is (= {:content expected-content
            :cursor-pos expected-pos
            :steps [[:editor/search-page]]}
           (default-keyup-result {:value value
                                  :cursor-pos cursor-pos
                                  :key "Process"
                                  :is-processed? true}))
        (str "Normalizes " value " at cursor " cursor-pos))))

(deftest default-keyup-handler-normalizes-hashtag-fullwidth-page-ref-input
  (is (= {:content "#[[]]"
          :cursor-pos 3
          :steps [[:editor/search-page-hashtag]]}
         (default-keyup-result {:value "#【】【】"
                                :cursor-pos 5
                                :key "Process"
                                :is-processed? true
                                :action :page-search-hashtag}))))

(deftest default-keyup-handler-ignores-non-page-ref-trigger-key
  (is (= {:content nil
          :cursor-pos nil
          :steps []}
         (default-keyup-result {:value "【【】】"
                                :cursor-pos 2
                                :key "a"}))))

(deftest keydown-not-matched-handler-wraps-selected-text-with-single-dollar
  (let [content (atom nil)
        cursor-pos (atom nil)
        selection-range (atom nil)
        input #js {:id "edit-block-test"
                   :value "inline math"
                   :setSelectionRange (fn [start end]
                                        (reset! selection-range [start end]))}
        event #js {:key "$"
                   :ctrlKey false
                   :metaKey false}
        selected "math"]
    (with-redefs [state/get-edit-input-id (constantly "edit-block-test")
                  state/get-input (constantly input)
                  state/get-editor-action (constantly nil)
                  state/set-state! (constantly nil)
                  state/set-block-content-and-last-pos! (fn [_input-id value' pos']
                                                          (reset! content value')
                                                          (reset! cursor-pos pos'))
                  gdom/getElement (constantly input)
                  util/get-selected-text (constantly selected)
                  util/stop (constantly nil)
                  cursor/pos (constantly 7)
                  cursor/move-cursor-to (fn [_ pos' & _]
                                          (reset! cursor-pos pos'))]
      ((editor/keydown-not-matched-handler :markdown) event nil)
      (is (= "inline $math$" @content))
      (is (= 8 @cursor-pos))
      (is (= [8 12] @selection-range)))))

(defn- keydown-dollar-without-selection-result
  [{:keys [value cursor-pos]}]
  (let [content (atom nil)
        cursor-pos' (atom nil)
        input #js {:id "edit-block-test"
                   :value value}
        event #js {:key "$"
                   :ctrlKey false
                   :metaKey false}]
    (with-redefs [state/get-edit-input-id (constantly "edit-block-test")
                  state/get-input (constantly input)
                  state/get-editor-action (constantly nil)
                  state/set-state! (constantly nil)
                  state/set-block-content-and-last-pos! (fn [_input-id value' pos']
                                                          (reset! content value')
                                                          (reset! cursor-pos' pos'))
                  gdom/getElement (constantly input)
                  util/get-selected-text (constantly "")
                  util/stop (constantly nil)
                  cursor/pos (constantly cursor-pos)
                  cursor/move-cursor-to (fn [_ pos' & _]
                                          (reset! cursor-pos' pos'))]
      ((editor/keydown-not-matched-handler :markdown) event nil)
      {:content @content
       :cursor-pos @cursor-pos'})))

(deftest keydown-not-matched-handler-expands-dollar-delimiters-without-selection
  (is (= {:content "inline $$"
          :cursor-pos 8}
         (keydown-dollar-without-selection-result {:value "inline "
                                                   :cursor-pos 7})))
  (is (= {:content "inline $$$$"
          :cursor-pos 9}
         (keydown-dollar-without-selection-result {:value "inline $$"
                                                   :cursor-pos 8}))))

(defn- delete-block-at-zero-pos-result
  [block]
  (let [deleted? (atom false)
        stopped? (atom false)
        input #js {:value ""}]
    (with-redefs [state/get-input (constantly input)
                  cursor/pos (constantly 0)
                  util/stop (fn [_] (reset! stopped? true))
                  state/get-current-repo (constantly test-helper/test-db)
                  state/get-edit-block (constantly block)
                  db/entity (fn [_] block)
                  ldb/get-left-sibling (constantly nil)
                  editor/get-state (constantly {:config {}})
                  editor/delete-block! (fn [_] (reset! deleted? true))]
      (#'editor/delete-block-when-zero-pos! nil)
      {:deleted? @deleted?
       :stopped? @stopped?})))

(deftest delete-block-when-zero-pos-keeps-asset-block-test
  (testing "Backspace at the start of an asset block does not delete the block"
    (is (= {:deleted? false
            :stopped? true}
           (delete-block-at-zero-pos-result
            {:db/id 1
             :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
             :block/title ""
             :block/page {:db/id 10}
             :logseq.property.asset/type "png"})))))

(deftest delete-block-when-zero-pos-keeps-comments-block-test
  (testing "Backspace at the start of a Comments block does not delete the block"
    (is (= {:deleted? false
            :stopped? true}
           (delete-block-at-zero-pos-result
            {:db/id 1
             :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
             :block/title ""
             :block/page {:db/id 10}
             :block/tags [{:db/ident :logseq.class/Comments}]})))))

(deftest delete-block-when-zero-pos-keeps-regular-empty-block-behavior-test
  (testing "Backspace at the start of a regular empty block still deletes it"
    (is (= {:deleted? true
            :stopped? true}
           (delete-block-at-zero-pos-result
            {:db/id 1
             :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
             :block/title ""
             :block/page {:db/id 10}})))))

(deftest move-to-prev-block-edit-fn-focuses-merged-asset-title-test
  (let [asset-block {:db/id 1
                     :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                     :block/title ""
                     :logseq.property.asset/type "png"}
        sibling-dom #js {:getAttribute #({"blockid" (str (:block/uuid asset-block))
                                          "containerid" nil} %)}
        edit-calls (atom [])]
    (with-redefs [db/entity (fn [lookup-ref]
                              (when (contains? #{[:block/uuid (:block/uuid asset-block)]
                                                 (:db/id asset-block)}
                                               lookup-ref)
                                asset-block))
                  editor/edit-block! (fn [block pos opts]
                                       (swap! edit-calls conj {:block block
                                                               :pos pos
                                                               :opts opts}))]
      (let [{:keys [new-content pos edit-block-f]} (#'editor/move-to-prev-block
                                                    test-helper/test-db
                                                    sibling-dom
                                                    "after")]
        (is (= "after" new-content))
        (is (= 0 pos))
        (edit-block-f)
        (is (= [{:block asset-block
                 :pos 0
                 :opts {:custom-content "after"
                        :tail-len 5
                        :container-id nil}}]
               @edit-calls))))))

(defn- handle-last-input-handler
  "Spied version of editor/handle-last-input"
  [{:keys [value cursor-pos editor-config]}]
  ;; Reset editor action in order to test result
  (state/set-editor-action! nil)
  ;; Default cursor pos to end of line
  (let [pos (or cursor-pos (count value))]
    (with-redefs [state/get-input (constantly #js {:value value})
                  state/get-editor-args (constantly [nil nil editor-config])
                  cursor/pos (constantly pos)
                  cursor/move-cursor-backward (constantly nil) ;; ignore if called
                  cursor/get-caret-pos (constantly {})]
      (editor/handle-last-input))))

(deftest handle-last-input-handler-test
  (testing "Command autocompletion"
    (handle-last-input-handler {:value "/"})
    (is (= :commands (state/get-editor-action))
        "Command search if only / has been typed")

    (handle-last-input-handler {:value "some words /"})
    (is (= :commands (state/get-editor-action))
        "Command search on start of new word")

    (handle-last-input-handler {:value "a line\n/"})
    (is (= :commands (state/get-editor-action))
        "Command search on start of a new line")

    (handle-last-input-handler {:value "/"
                                :editor-config {:comment-editor? true}})
    (is (= nil (state/get-editor-action))
        "No command search in comment editors")

    (handle-last-input-handler {:value "https://"})
    (is (= nil (state/get-editor-action))
        "No command search in middle of a word")

    (handle-last-input-handler {:value "#blah/"})
    (is (= nil (state/get-editor-action))
        "No command search after a tag search to allow for namespace completion"))

  (testing "Tag autocompletion"
    (handle-last-input-handler {:value "#"
                                :cursor-pos 1})
    (is (= :page-search-hashtag (state/get-editor-action))
        "Page search if only hashtag has been typed")

    (handle-last-input-handler {:value "foo #"
                                :cursor-pos 5})
    (is (= :page-search-hashtag (state/get-editor-action))
        "Page search if hashtag has been typed at EOL")

    (handle-last-input-handler {:value "#Some words"
                                :cursor-pos 1})
    (is (= :page-search-hashtag (state/get-editor-action))
        "Page search if hashtag is at start of line and there are existing words")

    (handle-last-input-handler {:value "foo #"
                                :cursor-pos 5})
    (is (= :page-search-hashtag (state/get-editor-action))
        "Page search if hashtag is at EOL and after a space")

    (handle-last-input-handler {:value "foo #bar"
                                :cursor-pos 5})
    (is (= :page-search-hashtag (state/get-editor-action))
        "Page search if hashtag is in middle of line and after a space")

    (handle-last-input-handler {:value "String#" :cursor-pos 7})
    (is (= nil (state/get-editor-action))
        "No page search if hashtag has been typed at end of a word")

    (handle-last-input-handler {:value "foo#bar" :cursor-pos 4})
    (is (= nil (state/get-editor-action))
        "No page search if hashtag is in middle of word")

    (handle-last-input-handler {:value "`String#gsub and String#`"
                                :cursor-pos (dec (count "`String#gsub and String#`"))})
    (is (= nil (state/get-editor-action))
        "No page search within backticks"))

  (testing "Comment editors do not open tag autocompletion"
    (handle-last-input-handler {:value "#"
                                :cursor-pos 1
                                :editor-config {:comment-editor? true}})
    (is (= nil (state/get-editor-action))
        "No tag search in comment editors"))
  ;; Reset state
  (state/set-editor-action! nil))

(deftest comment-editor-quote-trigger-does-not-convert-draft-block
  (let [input #js {:id "edit-block-test"
                   :value ">"}
        events (atom [])]
    (with-redefs [cursor/pos (constantly 1)
                  state/get-editor-args (constantly [nil nil {:comment-editor? true}])
                  state/set-edit-content! (fn [& _])
                  state/pub-event! (fn [event] (swap! events conj event))
                  editor/default-case-for-keyup-handler (fn [& _])]
      ((editor/keyup-handler nil input) #js {:key ">"} nil)
      (is (empty? @events)
          "Comment editor > should stay plain text instead of converting the draft to a quote block"))))

(deftest comment-editor-collapse-expand-shortcuts-do-not-touch-draft-blocks
  (let [draft-uuid #uuid "6a073572-fefe-44c5-8b43-267ccc715077"
        expanded (atom [])
        collapsed (atom [])]
    (with-redefs [state/editing? (constantly true)
                  state/get-editor-args (constantly [nil nil {:comment-editor? true}])
                  state/get-edit-block (constantly {:block/uuid draft-uuid})
                  editor/expand-block! (fn [block-id] (swap! expanded conj block-id))
                  editor/collapse-block! (fn [block-id] (swap! collapsed conj block-id))
                  util/stop (constantly nil)]
      (editor/expand! nil)
      (editor/collapse! nil)
      (is (empty? @expanded)
          "Comment editor expand shortcut should not expand synthetic draft blocks")
      (is (empty? @collapsed)
          "Comment editor collapse shortcut should not collapse synthetic draft blocks"))))

(deftest db-based-save-assets-honors-explicit-target-block
  (async done
    (let [draft-uuid #uuid "8789a99e-5147-41a1-a836-4e0a6f03fe9e"
          asset-uuid #uuid "146b4102-b3d4-4e74-9044-a1c4c3a93326"
          target-block {:block/uuid #uuid "aa2b426a-7357-452d-a5cc-f1d9117b1772"
                        :block/title "Comments"}
          inserted (atom nil)]
      (-> (p/with-redefs [assets-handler/ensure-assets-dir! (fn [_repo]
                                                              (p/resolved ["/tmp/repo" "assets"]))
                          model/get-today-journal-title (constantly "Today")
                          model/get-journal-page (constantly {:block/uuid #uuid "f43caf78-18c4-4724-99d2-b2f61f697a0e"})
                          state/get-edit-block (constantly {:block/uuid draft-uuid
                                                            :block/title ""})
                          state/get-edit-content (constantly "")
                          state/get-editor-args (constantly [nil nil {:comment-editor? true
                                                                      :comment-asset-target-block target-block}])
                          editor/new-asset-block (fn [_repo _file opts]
                                                   (p/resolved {:block/uuid (or (:block/uuid opts) asset-uuid)}))
                          outliner-op/insert-blocks! (fn [blocks target opts]
                                                       (reset! inserted {:blocks blocks
                                                                         :target target
                                                                         :opts opts}))
                          db/entity (fn [lookup]
                                      (when (= lookup [:block/uuid asset-uuid])
                                        {:block/uuid asset-uuid}))]
            (editor/db-based-save-assets! "repo" [#js {:name "image.jpeg"}]
                                          :target-block target-block))
          (p/then (fn [_]
                    (is (= target-block (:target @inserted)))
                    (is (= {:bottom? true
                            :keep-uuid? true
                            :replace-empty-target? false
                            :sibling? false}
                           (:opts @inserted)))))
          (p/finally done)))))

(deftest db-based-save-assets-ignores-stale-comment-target-without-explicit-target
  (async done
    (let [asset-uuid #uuid "6b326622-8fe8-463f-b625-70e5329d92d5"
          edit-block {:block/uuid #uuid "f387fbb5-ef2a-41f7-9b99-f49b91a61cde"
                      :block/title "Current block"}
          stale-comment-target {:block/uuid #uuid "4da73880-13d5-4952-86fc-eb1be04bb030"
                                :block/title "Stale comments"}
          inserted (atom nil)]
      (-> (p/with-redefs [assets-handler/ensure-assets-dir! (fn [_repo]
                                                              (p/resolved ["/tmp/repo" "assets"]))
                          model/get-today-journal-title (constantly "Today")
                          model/get-journal-page (constantly {:block/uuid #uuid "f43caf78-18c4-4724-99d2-b2f61f697a0e"})
                          state/get-edit-block (constantly edit-block)
                          state/get-edit-content (constantly "Current block")
                          state/get-editor-args (constantly [nil nil {:comment-editor? true
                                                                      :comment-asset-target-block stale-comment-target}])
                          editor/new-asset-block (fn [_repo _file opts]
                                                   (p/resolved {:block/uuid (or (:block/uuid opts) asset-uuid)}))
                          outliner-op/insert-blocks! (fn [blocks target opts]
                                                       (reset! inserted {:blocks blocks
                                                                         :target target
                                                                         :opts opts}))
                          db/entity (fn [lookup]
                                      (when (= lookup [:block/uuid asset-uuid])
                                        {:block/uuid asset-uuid}))]
            (editor/db-based-save-assets! "repo" [#js {:name "image.jpeg"}]))
          (p/then (fn [_]
                    (is (= edit-block (:target @inserted)))
                    (is (= {:bottom? true
                            :keep-uuid? true
                            :replace-empty-target? true
                            :sibling? true}
                           (:opts @inserted)))))
          (p/finally done)))))

(deftest save-block!
  (testing "Saving blocks with and without properties"
    (test-helper/load-test-files [{:page {:block/title "foo"}
                                   :blocks [{:block/title "foo"
                                             :build/properties {:logseq.property/heading 1}}]}])
    (let [repo test-helper/test-db
          page-uuid (:block/uuid (db/get-page "foo"))
          block-uuid (:block/uuid (model/get-block-by-page-name-and-block-route-name repo (str page-uuid) "foo"))]
      (editor/save-block! repo block-uuid "# bar")
      (is (= "bar" (:block/title (model/query-block-by-uuid block-uuid))))

      (editor/save-block! repo block-uuid "# bar")
      (is (= "bar" (:block/title (model/query-block-by-uuid block-uuid)))))))

(deftest save-current-block-sends-a-text-once-until-it-lands
  (async done
    (test-helper/load-test-files [{:page {:block/title "foo"}
                                   :blocks [{:block/title "bar"}]}])
    (let [block (some #(when (= "bar" (:block/title %)) %) (:block/_page (db/get-page "foo")))
          input-id (str "edit-block-" (:block/uuid block))
          input #js {:value "bar #lec"}
          ;; one promise per save sent; the db isn't touched, so the text stays unsaved
          sent (atom [])
          save! (fn [] (editor/save-current-block!))]
      (is (some? block))
      (-> (p/with-redefs [state/get-editor-action (constantly nil)
                          state/get-edit-block (constantly block)
                          state/get-edit-input-id (constantly input-id)
                          gdom/getElement (fn [id] (when (= input-id id) input))
                          editor/save-block-aux! (fn [_block _value _opts]
                                                   (let [landed (p/deferred)]
                                                     (swap! sent conj landed)
                                                     landed))]
            (let [first-save (save!)
                  again (save!)]
              (is (= 1 (count @sent)) "the text on its way isn't sent again (Esc twice)")
              (is (identical? first-save again) "the second save waits for the first")
              (set! (.-value input) "bar #lec more")
              (save!)
              (is (= 2 (count @sent)) "other text is sent")
              (set! (.-value input) "bar #lec")
              (save!)
              (is (= 3 (count @sent)) "and so is the first text again, after other text")
              (run! #(p/resolve! % nil) @sent)
              (p/let [_ (p/all @sent)]
                ;; not a p/let body form: that would wait for the save
                (let [_ (save!)]
                  (is (= 4 (count @sent)) "once its save landed, a text is sent again")
                  (run! #(p/resolve! % nil) @sent)))))
          (p/catch #(is (nil? %)))
          (p/finally (fn [] (done)))))))

(deftest save-current-block-joining-a-save-waits-for-what-follows-it
  (async done
    (test-helper/load-test-files [{:page {:block/title "foo"}
                                   :blocks [{:block/title "bar"}]}])
    (let [block (some #(when (= "bar" (:block/title %)) %) (:block/_page (db/get-page "foo")))
          input-id (str "edit-block-" (:block/uuid block))
          input #js {:value "bar #lec"}
          sent (atom [])
          happened (atom [])
          moved (p/deferred)]
      (-> (p/with-redefs [state/get-editor-action (constantly nil)
                          state/get-edit-block (constantly block)
                          state/get-edit-input-id (constantly input-id)
                          gdom/getElement (fn [id] (when (= input-id id) input))
                          editor/save-block-aux! (fn [_block _value _opts]
                                                   (let [landed (p/deferred)]
                                                     (swap! sent conj landed)
                                                     landed))]
            ;; an arrow key saves, then moves; Esc comes before the save lands
            ;; (one form: the body's forms are each waited for)
            (let [_arrow (#'editor/save-edit-block-once! block "bar #lec" {}
                                                         (fn [] (swap! happened conj :moved) moved))
                  esc (p/then (editor/save-current-block!)
                              (fn [_] (swap! happened conj :esc)))]
              (is (= 1 (count @sent)) "Esc doesn't send the arrow's text again")
              (p/resolve! (first @sent) nil)
              (p/let [_ (p/delay 10)]
                (is (= [:moved] @happened) "Esc waits while the arrow moves")
                (p/resolve! moved nil)
                (p/let [_ esc]
                  (is (= [:moved :esc] @happened) "and acts once it has")))))
          (p/catch #(is (nil? %)))
          (p/finally (fn [] (done)))))))

(deftest save-current-block-waits-for-a-move-that-joined-a-save-but-not-its-failure
  (async done
    (test-helper/load-test-files [{:page {:block/title "foo"}
                                   :blocks [{:block/title "bar"}]}])
    (let [block (some #(when (= "bar" (:block/title %)) %) (:block/_page (db/get-page "foo")))
          input-id (str "edit-block-" (:block/uuid block))
          input #js {:value "bar #lec"}
          sent (atom [])
          happened (atom [])
          moved (p/deferred)]
      (-> (p/with-redefs [state/get-editor-action (constantly nil)
                          state/get-edit-block (constantly block)
                          state/get-edit-input-id (constantly input-id)
                          gdom/getElement (fn [id] (when (= input-id id) input))
                          editor/save-block-aux! (fn [_block _value _opts]
                                                   (let [landed (p/deferred)]
                                                     (swap! sent conj landed)
                                                     landed))]
            ;; the block's own save (its auto-save) goes out; an arrow key
            ;; joins it to move once it lands; then Esc (one form: the
            ;; body's forms are each waited for)
            (let [_auto-save (editor/save-current-block!)
                  _arrow (#'editor/save-edit-block-once! block "bar #lec" {}
                                                         (fn [] (swap! happened conj :moved) moved))
                  esc (p/then (editor/save-current-block!)
                              (fn [_] (swap! happened conj :esc)))]
              (is (= 1 (count @sent)) "one save for all three")
              (p/resolve! (first @sent) nil)
              (p/let [_ (p/delay 10)]
                (is (= [:moved] @happened) "Esc waits for the move that joined the save")
                (p/reject! moved (ex-info "the move failed" {}))
                (p/let [_ esc]
                  (is (= [:moved :esc] @happened) "and acts though the move failed")))))
          (p/catch #(is (nil? %)))
          (p/finally (fn [] (done)))))))

(deftest save-current-block-takes-no-text-from-another-blocks-editor
  (test-helper/load-test-files [{:page {:block/title "foo"}
                                 :blocks [{:block/title "bar"}]}])
  (let [block (some #(when (= "bar" (:block/title %)) %) (:block/_page (db/get-page "foo")))
        ;; editing moved to "bar", whose editor isn't rendered yet: the
        ;; block left's is still focused, and is the input found
        left-id (str "edit-block-" (random-uuid))
        left #js {:value "top #lec"}
        sent (atom [])]
    (with-redefs [state/get-editor-action (constantly nil)
                  state/get-edit-block (constantly block)
                  state/get-edit-input-id (constantly left-id)
                  gdom/getElement (fn [id] (when (= left-id id) left))
                  editor/save-block-aux! (fn [_block value _opts] (swap! sent conj value) nil)]
      (editor/save-current-block!)
      (editor/save-current-block! {:force? true})
      (is (empty? @sent) "bar isn't saved with the text of the block left"))))

(deftest text-with-asset-title-test
  (let [f #'editor/text-with-asset-title]
    (is (= "zlib" (f "zlib" nil)) "nothing typed: the title")
    (is (= "zlib" (f "zlib" "  ")) "typed, then deleted: the title alone")
    (is (= "zlib hello" (f "zlib" " hello ")) "typed: after the title")
    (is (= "zlib" (f "zlib" "zlib")) "the title typed too: not twice")
    (is (= "zlib notes" (f "zlib" "zlib notes")) "text with the title already: as it is")
    (is (= "zlib zlibrary" (f "zlib" "zlibrary")))
    (is (= "zlib hello" (f "zlib" (f "zlib" "hello"))) "twice over: the same")))

(deftest save-current-block-keeps-the-title-an-asset-upload-gave-the-block
  (test-helper/load-test-files [{:page {:block/title "foo"}
                                 :blocks [{:block/title "zlib"}]}])
  (let [block (some #(when (= "zlib" (:block/title %)) %) (:block/_page (db/get-page "foo")))
        id (:block/uuid block)
        uploads @#'editor/*asset-uploads
        input-id (str "edit-block-" id)
        input #js {:value ""}
        session (atom 1)
        sent (atom [])]
    ;; the upload's tx is in the db: the block has the asset's title and checksum
    (d/transact! (db/get-db test-helper/test-db false)
                 [{:db/id (:db/id block) :logseq.property.asset/checksum "c1"}])
    (reset! uploads {id {:title "zlib" :checksum "c1" :inserted "zlib"}})
    (try
      (with-redefs [state/get-editor-action (constantly nil)
                    state/get-edit-block (constantly block)
                    state/get-edit-input-id (constantly input-id)
                    state/get-edit-session (fn [] @session)
                    gdom/getElement (fn [id] (when (= input-id id) input))
                    editor/save-block-aux! (fn [_block value _opts] (swap! sent conj value) nil)]
        (editor/save-current-block!)
        (is (empty? @sent) "the editor's blank text from before the upload isn't saved over the title")
        (is (= 1 (get-in @uploads [id :session])) "the block's edit, since the upload came in, is noted")
        (editor/save-current-block! {:force? true})
        (is (= ["zlib"] @sent) "nor when forced")

        (reset! sent [])
        (set! (.-value input) "hello")
        (editor/save-current-block!)
        (is (= ["zlib hello"] @sent) "text typed since the upload began goes after the title")
        (is (= "hello" (get-in @uploads [id :typed])) "and is noted as typed")

        (reset! sent [])
        (set! (.-value input) "zlib")
        (editor/save-current-block!)
        (is (empty? @sent) "the title typed too isn't saved twice")

        ;; Esc, and the block edited again: this edit shows the db's text
        (reset! sent [])
        (reset! session 2)
        (swap! uploads update id dissoc :typed)
        (editor/save-current-block!)
        (is (empty? @sent) "an edit begun since the upload came in: its title isn't taken for text typed")
        (editor/save-current-block! {:force? true})
        (is (= ["zlib"] @sent) "nor when forced")
        (reset! sent [])
        (set! (.-value input) "zlib more")
        (editor/save-current-block!)
        (is (= ["zlib more"] @sent) "what's typed into it is saved as it is")
        (reset! sent [])
        (set! (.-value input) "renamed")
        (editor/save-current-block!)
        (is (= ["renamed"] @sent) "its title replaced, too")
        (reset! sent [])
        (set! (.-value input) "")
        (editor/save-current-block!)
        (is (= [""] @sent) "or taken away")
        (is (nil? (get-in @uploads [id :typed])) "none of it noted as typed before the upload came in")
        (is (= 1 (get-in @uploads [id :session])) "the edit noted stays the one the upload came in to")

        (reset! sent [])
        (reset! uploads {})
        (editor/save-current-block!)
        (is (= [""] @sent) "once the upload is done, the editor's text is saved as it is"))
      (finally
        (reset! uploads {})))))

(deftest save-current-block-before-the-upload-is-in-the-db
  (test-helper/load-test-files [{:page {:block/title "foo"}
                                 :blocks [{:block/title "before"}]}])
  (let [block (some #(when (= "before" (:block/title %)) %) (:block/_page (db/get-page "foo")))
        id (:block/uuid block)
        uploads @#'editor/*asset-uploads
        input-id (str "edit-block-" id)
        input #js {:value "hello"}
        session (atom 1)
        sent (atom [])
        save! (fn [value & [opts]]
                (reset! sent [])
                (set! (.-value input) value)
                (editor/save-current-block! opts)
                @sent)]
    (try
      (with-redefs [state/get-editor-action (constantly nil)
                    state/get-edit-block (constantly block)
                    state/get-edit-input-id (constantly input-id)
                    state/get-edit-session (fn [] @session)
                    gdom/getElement (fn [id] (when (= input-id id) input))
                    editor/save-block-aux! (fn [_block value _opts] (swap! sent conj value) nil)]
        ;; the upload began: its file on its way, no transaction yet
        (reset! uploads {id {}})
        (is (= ["hello"] (save! "hello")) "the db worker has it before the upload's transaction: saved as it is")
        (is (= {id {:typed "hello"}} @uploads) "and noted as typed, for that transaction")

        ;; its transaction on its way: what's saved now, the db worker has after it
        (reset! uploads {id {:title "zlib" :checksum "c1" :inserted "zlib"}})
        (is (= ["zlib hello"] (save! "hello")) "text typed goes after the title")
        (is (= "hello" (get-in @uploads [id :typed])))
        (is (= ["zlib"] (save! "")) "typed, then deleted: the title alone")
        (is (= ["zlib"] (save! "zlib")) "the title typed too: not twice")
        (reset! session 7)
        (is (= ["zlib hello"] (save! "hello")) "any edit of the block until the upload is in the db shows its text from before")
        (is (= ["zlib hello"] (save! "hello" {:force? true})))
        (is (not (contains? (get @uploads id) :session)) "no edit noted before the upload is in the db"))
      (finally
        (reset! uploads {})))))

(deftest edit-uploaded-asset-block-keeps-text-typed-meanwhile
  (let [id #uuid "5d0f3c8e-6a52-4a8f-9a0e-1f7f8d1c2b3a"
        block {:block/uuid id
               :block/title "zlib"
               :logseq.property.asset/checksum "c1"}
        uploads @#'editor/*asset-uploads
        input-id (str "edit-block-" id)
        input #js {:value "" :selectionStart 0}
        *editing (atom input-id)
        edited (atom [])
        set-content (atom [])
        saved (atom 0)
        saved-block (atom [])
        edit-after-upload! (fn [& [upload b]]
                             (reset! uploads {id (merge {:title "zlib" :checksum "c1" :inserted "zlib"} upload)})
                             (reset! edited [])
                             (reset! set-content [])
                             (reset! saved 0)
                             (reset! saved-block [])
                             (#'editor/edit-uploaded-asset-block! (merge block b)))]
    (try
      (with-redefs [state/get-edit-input-id (fn [] @*editing)
                    state/get-edit-session (constantly 2)
                    gdom/getElement (fn [id] (when (= input-id id) input))
                    editor/edit-block! (fn [b pos & _] (swap! edited conj [(:block/uuid b) pos]) nil)
                    state/set-edit-content! (fn [& args] (swap! set-content conj (vec args)))
                    editor/save-current-block! (fn [& _] (swap! saved inc) nil)
                    editor/save-block! (fn [& args] (swap! saved-block conj (vec args)) nil)]
        (edit-after-upload!)
        (is (= [[id :max]] @edited) "nothing typed: edited from the asset's title, as before")
        (is (empty? @set-content))
        (is (contains? @uploads id) "the editor's blank text stays guarded until that edit is done")

        (set! (.-value input) "hello")
        (set! (.-selectionStart input) 5)
        (edit-after-upload!)
        (is (empty? @edited) "typed: not edited from the db's text, which would put it over what was typed")
        (is (= [[input-id "zlib hello" true 10]] @set-content) "the editor keeps it, after the title")
        (is (= 1 @saved) "and it's saved")
        (is (not (contains? @uploads id)) "the editor's text is no longer from before the upload")

        (set! (.-selectionStart input) 2)
        (edit-after-upload!)
        (is (= [[input-id "zlib hello" true 7]] @set-content) "the caret stays where it was in what was typed")

        (set! (.-value input) "")
        (edit-after-upload! {} {:block/title "zlib hello"})
        (is (empty? @edited) "typed and saved, then deleted: not edited from the db's text")
        (is (= [[input-id "zlib" true 4]] @set-content) "the title alone")
        (is (= 1 @saved))

        ;; Esc once the upload came in, and the block edited again
        (set! (.-value input) "renamed")
        (set! (.-selectionStart input) 7)
        (edit-after-upload! {:session 1})
        (is (and (empty? @edited) (empty? @set-content) (zero? @saved) (empty? @saved-block))
            "an edit begun since the upload came in already shows its title: left as it is")
        (is (= "renamed" (.-value input)))
        (edit-after-upload! {:session 2})
        (is (= [[input-id "zlib renamed" true 12]] @set-content) "the edit it came in to, though, is from before it")

        (reset! *editing (str "edit-block-" (random-uuid)))
        (edit-after-upload!)
        (is (empty? @edited) "another block being edited: the user left this one, and isn't brought back")
        (is (empty? @set-content))
        (is (empty? @saved-block))

        ;; the editor left before the upload's transaction was sent, its text saved
        (reset! *editing nil)
        (edit-after-upload! {:typed "hello" :inserted "zlib hello"} {:block/title "zlib hello"})
        (is (empty? @saved-block) "that transaction has the text saved, after the title: no more to save")
        (is (empty? @edited) "the editor left (Esc): the block isn't edited again")
        (edit-after-upload! {:typed "hello"} {:block/title "zlib more"})
        (is (empty? @saved-block) "the block's text changed since the transaction: left as it is")
        (is (empty? @edited)))
      (finally
        (reset! uploads {})))))

(defn- upload-paths-redefs
  "Runs `f` with an upload's collaborators stubbed: `*asset` gives the asset
  block for opts (or throws), `*insert` runs as the upload's transaction,
  `*entity` answers db/entity, `*edit` runs as edit-block!."
  [{:keys [*asset *insert *entity *edit]} f]
  (p/with-redefs [assets-handler/ensure-assets-dir! (fn [_repo]
                                                      (p/resolved ["/tmp/repo" "assets"]))
                  model/get-today-journal-title (constantly "Today")
                  model/get-journal-page (constantly {:block/uuid #uuid "f43caf78-18c4-4724-99d2-b2f61f697a0e"})
                  state/get-edit-content (constantly "")
                  editor/new-asset-block (fn [_repo _file opts] (@*asset opts))
                  outliner-op/insert-blocks! (fn [blocks target opts] (@*insert blocks target opts))
                  db/entity (fn [lookup] (@*entity lookup))
                  editor/edit-block! (fn [block pos & _] (@*edit block pos))]
    (f)))

(defn- asset-block
  [opts]
  (p/resolved {:block/uuid (:block/uuid opts)
               :block/title "zlib"
               :logseq.property.asset/checksum "c1"}))

(deftest db-based-save-assets-guards-the-edited-block-it-replaces-until-done
  (async done
    (let [edit-id #uuid "0b5f7f0e-2c1b-4f8e-8f6d-7d4c3b2a1908"
          uploads @#'editor/*asset-uploads
          at-start (atom nil)
          during (atom nil)
          inserted (atom nil)
          edited (atom nil)]
      (-> (upload-paths-redefs
           {:*asset (atom (fn [opts]
                            (reset! at-start @uploads)
                            (asset-block opts)))
            :*insert (atom (fn [blocks _target _opts]
                             (reset! inserted (mapv :block/title blocks))
                             (reset! during @uploads)))
            :*entity (atom (fn [lookup]
                             (when (= lookup [:block/uuid edit-id])
                               {:block/uuid edit-id :block/title "zlib"})))
            :*edit (atom (fn [block pos]
                           (reset! edited [(:block/uuid block) pos @uploads])
                           nil))}
           #(p/with-redefs [state/get-edit-block (constantly {:block/uuid edit-id
                                                              :block/title ""})
                            ;; still edited when the upload is done
                            state/get-edit-input-id (constantly (str "edit-block-" edit-id))
                            gdom/getElement (fn [id] (when (= id (str "edit-block-" edit-id)) #js {:value ""}))]
              (editor/db-based-save-assets! "repo" [#js {:name "zlib.pdf"}])))
          (p/then (fn [_]
                    (is (= {edit-id {}} @at-start) "the edited block is guarded from the upload's start")
                    (is (= ["zlib"] @inserted) "nothing typed: the block's title is the asset's")
                    (is (= {edit-id {:title "zlib" :checksum "c1" :inserted "zlib"}} @during)
                        "and while the upload's transaction is on its way")
                    (is (= [edit-id :max {edit-id {:title "zlib" :checksum "c1" :inserted "zlib"}}] @edited)
                        "and while it's edited from the asset's title")
                    (is (= {} @uploads) "then no more")))
          (p/catch #(is (nil? %)))
          (p/finally (fn []
                       (reset! uploads {})
                       (done)))))))

(deftest db-based-save-assets-inserts-the-text-typed-meanwhile-after-the-title
  (async done
    (let [edit-id #uuid "6a1f2b3c-4d5e-4f60-8172-93a4b5c6d7e8"
          uploads @#'editor/*asset-uploads
          to-save #'editor/text-to-save-while-asset-upload!
          editing (atom nil)
          input #js {:value "typed"}
          inserted (atom [])
          saved-after (atom [])
          upload! (fn []
                    (editor/db-based-save-assets! "repo" [#js {:name "zlib.pdf"}]))]
      (-> (upload-paths-redefs
           {:*asset (atom (fn [opts]
                            ;; the file on its way: Esc, the text typed saved
                            (swap! saved-after conj (to-save {:block/uuid edit-id} "hello"))
                            (asset-block opts)))
            :*insert (atom (fn [blocks _target _opts]
                             (swap! inserted conj [(mapv :block/title blocks) (get-in @uploads [edit-id :inserted])])
                             ;; the transaction on its way: the db worker has what's saved now after it
                             (swap! saved-after conj (to-save {:block/uuid edit-id} "hello more"))
                             ;; then the block left
                             (reset! editing nil)))
            :*entity (atom (fn [lookup]
                             (when (= lookup [:block/uuid edit-id])
                               {:block/uuid edit-id :block/title "zlib hello more"})))
            :*edit (atom (fn [_block _pos] nil))}
           #(p/with-redefs [state/get-edit-block (constantly {:block/uuid edit-id
                                                              :block/title ""})
                            state/get-edit-input-id (fn [] @editing)
                            gdom/getElement (fn [id] (when (= id @editing) input))]
              (p/do!
               (upload!)
               ;; the block still edited when the transaction is sent: its editor's text
               (reset! editing (str "edit-block-" edit-id))
               (upload!))))
          (p/then (fn [_]
                    (is (= [["zlib hello"] "zlib hello"] (first @inserted))
                        "text saved while the file was on its way: the transaction has it, after the title")
                    (is (= [["zlib typed"] "zlib typed"] (second @inserted))
                        "the block still edited: its editor's text, after the title")
                    (is (= ["hello" "zlib hello more" "hello" "zlib hello more"] @saved-after)
                        "saved as it is before the transaction is sent; after it, after the title")
                    (is (= {} @uploads))))
          (p/catch #(is (nil? %)))
          (p/finally (fn []
                       (reset! uploads {})
                       (done)))))))

(deftest edit-uploaded-asset-block-saves-again-text-the-upload-took-away
  (async done
    (let [id #uuid "8b7c6d5e-4f30-4a21-9b8c-7d6e5f4a3b2c"
          uploads @#'editor/*asset-uploads
          happened (atom [])]
      (reset! uploads {id {:title "zlib" :checksum "c1" :inserted "zlib" :typed "hello"}})
      (-> (p/with-redefs [state/get-edit-input-id (constantly nil)
                          editor/save-block! (fn [_repo _block value]
                                               (swap! happened conj [:saved value])
                                               (p/delay 5))
                          editor/edit-block! (fn [_block pos & _]
                                               (swap! happened conj [:edited pos])
                                               nil)]
            (#'editor/edit-uploaded-asset-block! {:block/uuid id
                                                  :block/title "zlib"
                                                  :logseq.property.asset/checksum "c1"}))
          (p/then (fn [_]
                    (is (= [[:saved "zlib hello"]] @happened)
                        "saved again, after the title; the block, no longer edited, isn't edited again")))
          (p/catch #(is (nil? %)))
          (p/finally (fn []
                       (reset! uploads {})
                       (done)))))))

(deftest db-based-save-assets-notes-the-edit-the-upload-came-in-to
  (async done
    (let [edit-id #uuid "3e1d6c2a-9b7f-4c55-8a1e-2f6b9d0c4e7a"
          uploads @#'editor/*asset-uploads
          session-ref (:editor/session @state/state)
          watch-key [::editor/asset-upload edit-id]
          in-db? (atom false)
          noted (atom [])]
      (-> (upload-paths-redefs
           {:*asset (atom asset-block)
            :*insert (atom (fn [_blocks _target _opts]
                             ;; Esc, and the block edited again, before the upload is in the db
                             (swap! session-ref inc)
                             (swap! noted conj (get-in @uploads [edit-id :session] :none))
                             ;; it comes in
                             (reset! in-db? true)
                             (let [then @session-ref]
                               ;; Esc, and the block edited again
                               (swap! session-ref inc)
                               (swap! noted conj (= then (get-in @uploads [edit-id :session])))
                               (swap! session-ref inc)
                               (swap! noted conj (= then (get-in @uploads [edit-id :session]))))))
            :*entity (atom (fn [lookup]
                             (when (= lookup [:block/uuid edit-id])
                               (cond-> {:block/uuid edit-id}
                                 @in-db? (assoc :logseq.property.asset/checksum "c1")))))
            :*edit (atom (fn [_block _pos] nil))}
           #(p/with-redefs [state/get-edit-block (constantly {:block/uuid edit-id
                                                              :block/title ""})]
              (p/let [_ (editor/db-based-save-assets! "repo" [#js {:name "zlib.pdf"}])
                      done-uploads @uploads]
                ;; were edits still watched, this one would be noted
                (reset! uploads {edit-id {:title "zlib" :checksum "c1"}})
                (swap! session-ref inc)
                [done-uploads @uploads])))
          (p/then (fn [[done-uploads after]]
                    (is (= [:none true true] @noted)
                        "the edit noted is the one the block had when the upload came into the db")
                    (is (= {} done-uploads))
                    (is (= {edit-id {:title "zlib" :checksum "c1"}} after) "edits are no more watched once done")))
          (p/catch #(is (nil? %)))
          (p/finally (fn []
                       (reset! uploads {})
                       (remove-watch session-ref watch-key)
                       (done)))))))

(deftest db-based-save-assets-leaves-no-guard-behind-on-any-path
  (async done
    (let [edit-id #uuid "c4d3e2f1-0a9b-4c8d-8e7f-6a5b4c3d2e1f"
          uploads @#'editor/*asset-uploads
          session-ref (:editor/session @state/state)
          in-db (fn [lookup]
                  (when (= lookup [:block/uuid edit-id])
                    {:block/uuid edit-id :block/title "zlib" :logseq.property.asset/checksum "c1"}))
          *asset (atom asset-block)
          *insert (atom (fn [_ _ _] nil))
          *entity (atom in-db)
          *edit (atom (fn [_ _] nil))
          during (atom nil)
          paths [["done" {}]
                 ["the file not written" {:asset (fn [_] (p/rejected (ex-info "disk full" {})))}]
                 ["the asset in the graph already" {:asset (fn [_] (p/resolved nil))}]
                 ["the transaction failing" {:insert (fn [_ _ _] (throw (ex-info "invalid outliner data" {})))}]
                 ["editing the block afterwards failing" {:edit (fn [_ _] (throw (ex-info "no editor" {})))}]
                 ["the block deleted meanwhile" {:entity (constantly nil)}]]
          run-path (fn [[_ {:keys [asset insert entity edit]}]]
                     (reset! *asset (or asset asset-block))
                     (reset! *insert (fn [blocks target opts]
                                       (reset! during (contains? @uploads edit-id))
                                       (when insert (insert blocks target opts))))
                     (reset! *entity (or entity in-db))
                     (reset! *edit (or edit (fn [_ _] nil)))
                     (reset! during nil)
                     (p/let [outcome (-> (editor/db-based-save-assets! "repo" [#js {:name "zlib.pdf"}])
                                         (p/then (constantly :resolved))
                                         (p/catch (constantly :rejected)))
                             left @uploads]
                       ;; were the edits still watched, this one would be noted
                       (reset! *entity in-db)
                       (reset! uploads {edit-id {:title "zlib" :checksum "c1"}})
                       (swap! session-ref inc)
                       (let [watched? (contains? (get @uploads edit-id) :session)]
                         (reset! uploads {})
                         [outcome @during left watched?])))]
      (-> (upload-paths-redefs
           {:*asset *asset :*insert *insert :*entity *entity :*edit *edit}
           #(p/with-redefs [state/get-edit-block (constantly {:block/uuid edit-id
                                                              :block/title ""})
                            ;; still edited when the upload is done: edited again
                            state/get-edit-input-id (constantly (str "edit-block-" edit-id))
                            gdom/getElement (fn [id] (when (= id (str "edit-block-" edit-id)) #js {:value ""}))]
              ;; one path after the other
              (reduce (fn [results path]
                        (p/let [results results
                                result (run-path path)]
                          (conj results [(first path) result])))
                      (p/resolved [])
                      paths)))
          (p/then (fn [results]
                    (is (= [["done" [:resolved true {} false]]
                            ["the file not written" [:rejected nil {} false]]
                            ["the asset in the graph already" [:resolved nil {} false]]
                            ["the transaction failing" [:rejected true {} false]]
                            ["editing the block afterwards failing" [:rejected true {} false]]
                            ["the block deleted meanwhile" [:resolved true {} false]]]
                           results)
                        "on every path: no marker left, no edit watched")))
          (p/catch #(is (nil? %)))
          (p/finally (fn []
                       (reset! uploads {})
                       (remove-watch session-ref [::editor/asset-upload edit-id])
                       (done)))))))

(deftest db-based-save-assets-guards-each-of-two-uploads-on-their-way
  (async done
    (let [id-1 #uuid "1a2b3c4d-5e6f-4a1b-8c2d-3e4f5a6b7c8d"
          id-2 #uuid "2b3c4d5e-6f7a-4b2c-9d3e-4f5a6b7c8d9e"
          uploads @#'editor/*asset-uploads
          session-ref (:editor/session @state/state)
          *editing (atom id-1)
          files (atom {})
          seen (atom [])
          in-db (atom #{})]
      (-> (upload-paths-redefs
           {:*asset (atom (fn [opts]
                            (let [d (p/deferred)]
                              (swap! files assoc (:block/uuid opts) d)
                              (p/then d (fn [_]
                                          {:block/uuid (:block/uuid opts)
                                           :block/title (str "file-" (if (= id-1 (:block/uuid opts)) 1 2))
                                           :logseq.property.asset/checksum (str "c-" (:block/uuid opts))})))))
            :*insert (atom (fn [blocks _ _]
                             (let [id (:block/uuid (first blocks))]
                               (swap! in-db conj id)
                               ;; the other block edited: a new edit, noted for this upload only
                               (swap! session-ref inc)
                               (swap! seen conj [id (set (keys @uploads))
                                                 (contains? (get @uploads id-1) :session)
                                                 (contains? (get @uploads id-2) :session)]))))
            :*entity (atom (fn [[_ id]]
                             (when (contains? @in-db id)
                               {:block/uuid id
                                :logseq.property.asset/checksum (str "c-" id)})))
            :*edit (atom (fn [_ _] nil))}
           #(p/with-redefs [state/get-edit-block (fn [] {:block/uuid @*editing :block/title ""})]
              (let [first-upload (editor/db-based-save-assets! "repo" [#js {:name "a.pdf"}])
                    ;; the other block edited, an upload into it too
                    second-upload (p/do! (p/delay 0)
                                         (reset! *editing id-2)
                                         (editor/db-based-save-assets! "repo" [#js {:name "b.pdf"}]))]
                (p/let [_ (p/delay 5)
                        both @uploads
                        _ (p/resolve! (get @files id-1) nil)
                        _ first-upload
                        _ (p/resolve! (get @files id-2) nil)
                        _ second-upload]
                  both))))
          (p/then (fn [both]
                    (is (= #{id-1 id-2} (set (keys both))) "both blocks guarded at once")
                    (is (= [[id-1 #{id-1 id-2} true false]
                            [id-2 #{id-2} false true]]
                           @seen)
                        "each upload notes the edit its block had when it came in, the other's untouched")
                    (is (= {} @uploads) "both done: no guard left")))
          (p/catch #(is (nil? %)))
          (p/finally (fn []
                       (reset! uploads {})
                       (remove-watch session-ref [::editor/asset-upload id-1])
                       (remove-watch session-ref [::editor/asset-upload id-2])
                       (done)))))))

(deftest block-default-collapsed-respects-ignore-block-collapsed-flag
  (with-redefs [db/entity (constantly nil)]
    (is (true? (editor/block-default-collapsed?
                {:block/collapsed? true}
                {})))
    (is (not (editor/block-default-collapsed?
              {:block/collapsed? true}
              {:ignore-block-collapsed? true}))
        "Flashcard review should be able to ignore persisted collapsed state")
    (is (true? (editor/block-default-collapsed?
                {:block/collapsed? false}
                {:ignore-block-collapsed? true
                 :default-collapsed? true}))
        "Ignore flag should not disable other default-collapsed rules")))

(deftest load-children-respects-ignore-block-collapsed-flag
  (is (false? (#'editor/load-children?
               {:block/collapsed? true}
               nil
               false))
      "Collapsed blocks should not load children by default")
  (is (true? (#'editor/load-children?
              {:block/collapsed? true}
              nil
              true))
      "Flashcard answer mode should force loading children for collapsed blocks")
  (is (true? (#'editor/load-children?
              {:block/collapsed? true}
              false
              false))
      "Temporary expanded UI state should load children")
  (is (false? (#'editor/load-children?
               {:block/collapsed? false}
               true
               false))
      "Temporary collapsed UI state should skip children loading"))

(deftest paste-cut-recycled-block-moves-existing-node-out-of-recycle
  (test-helper/load-test-files [{:page {:block/title "Page 1"}
                                 :blocks [{:block/title "source"}]}
                                {:page {:block/title "Page 2"}
                                 :blocks [{:block/title "target"}]}])
  (let [source (test-helper/find-block-by-content "source")
        target (test-helper/find-block-by-content "target")
        recycle-page (db/get-page "Recycle")]
    (outliner-core/delete-blocks! (db/get-db test-helper/test-db false) [source] {})
    (state/set-block-op-type! :cut)
    (editor/paste-blocks [{:block/uuid (:block/uuid source)
                           :block/title "source"}]
                         {:target-block target
                          :sibling? true
                          :keep-uuid? true
                          :ops-only? true})
    (let [source' (db/entity [:block/uuid (:block/uuid source)])]
      (is (= (:db/id (:block/page target)) (:db/id (:block/page source'))))
      (is (= (:db/id (:block/parent target)) (:db/id (:block/parent source'))))
      (is (nil? (:logseq.property/deleted-at source')))
      (is (nil? (:logseq.property.recycle/original-page source')))
      (is (not= (:db/id recycle-page) (:db/id (:block/page source')))))))

(deftest paste-og-copied-heading-page-refs-creates-journal-pages
  (async done
    (test-helper/load-test-files [{:page {:block/title "Paste target"}
                                   :blocks [{:block/title "target"}]}])
    (db/transact! [{:db/ident :logseq.class/Journal
                    :logseq.property.journal/title-format "yyyy-MM-dd"}])
    (let [target (test-helper/find-block-by-content "target")
          clipboard "- ## [[2026-06-15]]\n\t- Nudeln mit Soße"]
      ;; done once the redefs are undone, not inside them: the next test
      ;; would start with these still in place and lose its own
      (-> (p/with-redefs [state/get-edit-block (constantly target)
                          state/get-edit-content (constantly (:block/title target))
                          state/get-block-op-type (constantly nil)
                          state/set-block-op-type! (constantly nil)
                          editor/edit-block! (constantly nil)]
            (-> (#'paste-handler/paste-text-parseable :markdown clipboard)
                (p/then
                 (fn [_]
                   (let [db (db/get-db)
                         journal-id (ffirst (d/q '[:find ?e
                                                   :where
                                                   [?e :block/journal-day 20260615]]
                                                 db))
                         journal (d/entity db journal-id)
                         heading-block (ffirst
                                        (d/q '[:find (pull ?b [:block/title
                                                               :logseq.property/heading
                                                               {:block/refs [:db/id :block/title :block/journal-day]}])
                                               :where
                                               [?b :logseq.property/heading 2]
                                               [?b :block/refs ?r]
                                               [?r :block/journal-day 20260615]]
                                             db))]
                     (is (= "2026-06-15" (:block/title journal)))
                     (is (= 20260615 (:block/journal-day journal)))
                     (is (= {:logseq.property/heading 2
                             :block/title (str "[[" (:block/uuid journal) "]]")}
                            (select-keys heading-block [:block/title :logseq.property/heading])))
                     (is (= [20260615]
                            (mapv :block/journal-day (:block/refs heading-block)))))))
                (p/catch
                 (fn [e]
                   (is false (str e))))))
          (p/finally (fn [] (done)))))))

(deftest paste-og-copied-heading-page-refs-uses-default-journal-title
  (async done
    (test-helper/load-test-files [{:page {:block/title "Paste target"}
                                   :blocks [{:block/title "target"}]}])
    (let [target (test-helper/find-block-by-content "target")
          clipboard "- ## [[2026-06-15]]\n\t- Nudeln mit Soße"]
      ;; done once the redefs are undone, not inside them: the next test
      ;; would start with these still in place and lose its own
      (-> (p/with-redefs [state/get-edit-block (constantly target)
                          state/get-edit-content (constantly (:block/title target))
                          state/get-block-op-type (constantly nil)
                          state/set-block-op-type! (constantly nil)
                          editor/edit-block! (constantly nil)]
            (-> (#'paste-handler/paste-text-parseable :markdown clipboard)
                (p/then
                 (fn [_]
                   (let [db (db/get-db)
                         journal-id (ffirst (d/q '[:find ?e
                                                   :where
                                                   [?e :block/journal-day 20260615]]
                                                 db))
                         journal (d/entity db journal-id)
                         heading-block (ffirst
                                        (d/q '[:find (pull ?b [:block/title
                                                               :logseq.property/heading
                                                               {:block/refs [:db/id :block/title :block/journal-day]}])
                                               :where
                                               [?b :logseq.property/heading 2]
                                               [?b :block/refs ?r]
                                               [?r :block/journal-day 20260615]]
                                             db))]
                     (is (= "Jun 15th, 2026" (:block/title journal)))
                     (is (= 20260615 (:block/journal-day journal)))
                     (is (= {:logseq.property/heading 2
                             :block/title (str "[[" (:block/uuid journal) "]]")}
                            (select-keys heading-block [:block/title :logseq.property/heading])))
                     (is (= [20260615]
                            (mapv :block/journal-day (:block/refs heading-block)))))))
                (p/catch
                 (fn [e]
                   (is false (str e))))))
          (p/finally (fn [] (done)))))))

(deftest focused-root-block-operation-guards-test
  (let [root-block {:db/id 1}
        focused-root-block {:db/id 1}
        root-child-block {:db/id 2
                          :block/parent {:db/id 1}}
        non-root-block {:db/id 3
                        :block/parent {:db/id 9}}
        comments-area {:db/id 4
                       :block/tags [{:db/ident :logseq.class/Comments}]}
        comment-block {:db/id 5
                       :block/parent comments-area}]
    (testing "Root block cannot be indented or outdented when focused"
      (is (false? (#'editor/block-eligible-for-indent-outdent? root-block true focused-root-block)))
      (is (false? (#'editor/block-eligible-for-indent-outdent? root-block false focused-root-block))))
    (testing "A direct child of focused root cannot be outdented but can be indented"
      (is (false? (#'editor/block-eligible-for-indent-outdent? root-child-block false focused-root-block)))
      (is (true? (#'editor/block-eligible-for-indent-outdent? root-child-block true focused-root-block))))
    (testing "Non-root blocks keep normal indent/outdent behavior"
      (is (true? (#'editor/block-eligible-for-indent-outdent? non-root-block true focused-root-block)))
      (is (true? (#'editor/block-eligible-for-indent-outdent? non-root-block false focused-root-block))))
    (testing "Root block cannot move up/down when focused"
      (is (false? (#'editor/block-eligible-for-move-up-down? root-block focused-root-block)))
      (is (true? (#'editor/block-eligible-for-move-up-down? non-root-block focused-root-block))))
    (testing "Comment area and comment blocks cannot be indented, outdented, or moved up/down"
      (is (false? (#'editor/block-eligible-for-indent-outdent? comments-area true focused-root-block)))
      (is (false? (#'editor/block-eligible-for-indent-outdent? comment-block true focused-root-block)))
      (is (false? (#'editor/block-eligible-for-indent-outdent? comments-area false focused-root-block)))
      (is (false? (#'editor/block-eligible-for-indent-outdent? comment-block false focused-root-block)))
      (is (false? (#'editor/block-eligible-for-move-up-down? comments-area focused-root-block)))
      (is (false? (#'editor/block-eligible-for-move-up-down? comment-block focused-root-block))))))

(deftest navigable-sibling-block-skips-comment-items-test
  (let [current-node (js-obj "id" "current")
        comment-node (js-obj "id" "comment"
                             "blockid" "6a073572-fefe-44c5-8b43-267ccc715077")
        target-node (js-obj "id" "target"
                            "blockid" "fd94c4c7-bfb8-49d5-bbb1-46617e4f2154")
        comments-area {:block/tags [{:db/ident :logseq.class/Comments}]}
        comment-uuid #uuid "6a073572-fefe-44c5-8b43-267ccc715077"
        target-uuid #uuid "fd94c4c7-bfb8-49d5-bbb1-46617e4f2154"
        sibling-f (fn [node _opts]
                    (cond
                      (= node current-node) comment-node
                      (= node comment-node) target-node))]
    (with-redefs [db/entity (fn [& args]
                              (case (second (first args))
                                #uuid "6a073572-fefe-44c5-8b43-267ccc715077" {:block/uuid comment-uuid
                                                                              :block/parent comments-area}
                                #uuid "fd94c4c7-bfb8-49d5-bbb1-46617e4f2154" {:block/uuid target-uuid}
                                nil))]
      (is (true? (#'editor/comment-item-node? comment-node)))
      (is (= target-node (#'editor/navigable-sibling-block current-node sibling-f {}))))))

(deftest navigable-sibling-block-skips-comments-area-test
  (let [current-node (js-obj "id" "current")
        comments-node (js-obj "id" "comments"
                              "data-comments-area" "true")
        target-node (js-obj "id" "target")
        sibling-f (fn [node _opts]
                    (cond
                      (= node current-node) comments-node
                      (= node comments-node) target-node))]
    (is (= target-node (#'editor/navigable-sibling-block current-node sibling-f {}))
        "Cursor boundary navigation should skip comments area")))

(deftest navigable-sibling-block-enters-comments-area-for-up-down-test
  (let [current-node (js-obj "id" "current")
        comments-node (js-obj "id" "comments"
                              "data-comments-area" "true")
        target-node (js-obj "id" "target")
        sibling-f (fn [node _opts]
                    (cond
                      (= node current-node) comments-node
                      (= node comments-node) target-node))]
    (is (= comments-node (#'editor/navigable-sibling-block current-node sibling-f {:up-down? true}))
        "Up/down navigation should enter comments instead of skipping the comments area")))

(deftest navigable-sibling-block-skips-open-comments-subtree-for-left-right-test
  (let [current-node (js-obj "id" "current")
        comment-node (js-obj "id" "comment" "nodeType" 1)
        comments-node (js-obj "id" "comments"
                              "data-comments-area" "true"
                              "nodeType" 1
                              "contains" (fn [node] (= node comment-node)))
        target-node (js-obj "id" "target")
        sibling-f (fn [node _opts]
                    (cond
                      (= node current-node) comments-node
                      (= node comments-node) comment-node))]
    (with-redefs [util/get-blocks-noncollapse (fn [] [current-node comments-node comment-node target-node])]
      (is (= target-node (#'editor/navigable-sibling-block current-node sibling-f {:direction :right}))
          "Left/right navigation should skip the whole open comments subtree"))))

(deftest navigable-sibling-block-skips-comment-item-before-block-below-comments-test
  (let [target-node (js-obj "id" "target")
        comments-node (js-obj "id" "comments"
                              "data-comments-area" "true")
        comment-uuid #uuid "6a073572-fefe-44c5-8b43-267ccc715077"
        comment-node (js-obj "id" "comment"
                             "blockid" (str comment-uuid))
        current-node (js-obj "id" "current")
        comments-area {:block/tags [{:db/ident :logseq.class/Comments}]}
        sibling-f (fn [node _opts]
                    (when (= node current-node)
                      comment-node))]
    (with-redefs [db/entity (fn [& args]
                              (case (second (first args))
                                #uuid "6a073572-fefe-44c5-8b43-267ccc715077" {:block/uuid comment-uuid
                                                                              :block/parent comments-area}
                                nil))
                  util/get-blocks-noncollapse (fn [] [target-node comments-node comment-node current-node])]
      (is (= target-node (#'editor/navigable-sibling-block current-node sibling-f {:direction :left}))
          "Left/right navigation from a block below open comments should skip comment items and the comments area"))))

(deftest enter-comments-area-node-focuses-reply-input-test
  (let [comments-id #uuid "6a073572-fefe-44c5-8b43-267ccc715077"
        focused? (atom false)
        selected (atom nil)
        input (js-obj "focus" #(reset! focused? true))
        comments-node (js-obj "id" "comments"
                              "blockid" (str comments-id)
                              "data-collapsed" "false"
                              "querySelector" (fn [_selector] input))]
    (with-redefs [state/clear-edit! (fn [])
                  state/get-current-page (fn [] (str comments-id))
                  state/exit-editing-and-set-selected-blocks! (fn [blocks] (reset! selected blocks))]
      (#'editor/enter-comments-area-node! comments-node)
      (is (true? @focused?)
          "Open comments should focus the reply input when the comments block is the current page")
      (is (nil? @selected)
          "Open comments should not select the comments area when the reply input exists"))))

(deftest enter-comments-area-node-activates-inline-reply-placeholder-test
  (let [selected (atom nil)
        clicked? (atom false)
        comments-id #uuid "6a073572-fefe-44c5-8b43-267ccc715077"
        placeholder (js-obj "click" #(reset! clicked? true))
        comments-node (js-obj "id" "comments"
                              "blockid" (str comments-id)
                              "data-collapsed" "false"
                              "querySelector" (fn [selector]
                                                (when (= selector ".ls-comment-reply-placeholder")
                                                  placeholder)))]
    (with-redefs [state/clear-edit! (fn [])
                  state/get-current-page (fn [] "fd94c4c7-bfb8-49d5-bbb1-46617e4f2154")
                  state/exit-editing-and-set-selected-blocks! (fn [blocks] (reset! selected blocks))]
      (#'editor/enter-comments-area-node! comments-node)
      (is (true? @clicked?)
          "Open inline comments should activate the reply placeholder when entered by arrow navigation")
      (is (nil? @selected)))))

(deftest enter-comments-area-node-selects-collapsed-comments-test
  (let [selected (atom nil)
        comments-node (js-obj "id" "comments"
                              "data-collapsed" "true")]
    (with-redefs [state/clear-edit! (fn [])
                  state/exit-editing-and-set-selected-blocks! (fn [blocks] (reset! selected blocks))]
      (#'editor/enter-comments-area-node! comments-node)
      (is (= [comments-node] @selected)
          "Collapsed comments should be selected for keyboard shortcuts"))))
