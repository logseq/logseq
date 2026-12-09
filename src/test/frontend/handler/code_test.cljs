(ns frontend.handler.code-test
  (:require ["fs" :as fs-node]
            ["fs/promises" :as fsp]
            ["path" :as node-path]
            [cljs.test :refer [async deftest is testing]]
            [electron.ipc :as ipc]
            [frontend.db.async :as db-async]
            [frontend.handler.code :as code-handler]
            [frontend.handler.db-based.editor :as db-editor-handler]
            [frontend.handler.editor :as editor-handler]
            [frontend.state :as state]
            [frontend.test.node-fixtures :as node-fixtures]
            [frontend.test.node-helper :as test-node-helper]
            [frontend.util :as util]
            [promesa.core :as p]))

(deftest save-code-editor-saves-graph-file-after-worker-file-lookup-test
  (async done
    (let [repo "logseq_db_code_handler"
          worker-calls (atom [])
          saved-files (atom [])
          textarea #js {:dataset #js {:v "old content"}
                        :defaultValue "old content"
                        :value "new content"}
          editor #js {:save (fn [])
                      :getTextArea (fn [] textarea)}
          previous-state (state/get-state)]
      (state/swap-state! assoc
             :git/current-repo repo
             :editor/code-block-context {:config {:file-path "logseq/config.edn"}
                                         :state nil
                                         :editor editor})
      (-> (p/with-redefs [state/<invoke-db-worker
                          (fn [& args]
                            (swap! worker-calls conj args)
                            (p/resolved {:db/id 1}))
                          db-editor-handler/save-file!
                          (fn [path content]
                            (swap! saved-files conj [path content])
                            (p/resolved nil))]
            (code-handler/save-code-editor!))
          (p/then
           (fn [_]
            (is (= [[:thread-api/pull repo [:db/id] [:file/path "logseq/config.edn"]]]
                   @worker-calls))
            (is (= [["logseq/config.edn" "new content"]]
                    @saved-files))
             (is (= "new content" (.-v ^js (.-dataset textarea))))))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally
           (fn []
             (state/replace-state! previous-state)
             (done)))))))

(defn- <save-code-snippet!
  "Saves a code snippet edited from \"OLD\" to \"NEW\" in block \"aaOLDzz\" while
  `edit-block-f` (given the code block) is the block whose editor is open.
  Resolves to {:block :edit-content :saved-block}."
  [edit-block-f]
  (let [repo "logseq_db_code_block_handler"
        block-uuid (random-uuid)
        block {:db/id 42
               :block/uuid block-uuid
               :block/raw-title "aaOLDzz"}
        edit-content (atom nil)
        saved-block (atom nil)
        textarea #js {:dataset #js {:v "OLD"}
                        :defaultValue "OLD"
                        :value "NEW"}
          editor #js {:save (fn [])
                      :getTextArea (fn [] textarea)}
          previous-state (state/get-state)]
      (state/swap-state! assoc
             :git/current-repo repo
             :editor/code-block-context {:config {:block/uuid block-uuid}
                                         :state {:code-options (atom {:pos_meta {:start_pos 4
                                                                                 :end_pos 7}})}
                                         :editor editor})
      (-> (p/with-redefs [db-async/<get-block
                          (fn [repo' block-id opts]
                            (is (= repo repo'))
                            (is (= block-uuid block-id))
                            (is (= {:children? false} opts))
                            (p/resolved block))
                          state/get-edit-input-id
                          (constantly "edit-input")
                          state/get-edit-block
                          (constantly (edit-block-f block))
                          state/set-edit-content!
                          (fn [input-id content]
                            (reset! edit-content [input-id content]))
                          editor-handler/save-block-if-changed!
                          (fn [block' content]
                            (reset! saved-block [block' content])
                            (p/resolved nil))]
            (code-handler/save-code-editor!))
          (p/then
           (fn [_]
             {:block block :edit-content @edit-content :saved-block @saved-block}))
          (p/finally
           (fn []
             (state/replace-state! previous-state))))))

(deftest save-code-editor-saves-code-snippet-after-worker-block-lookup-test
  (async done
    (-> (<save-code-snippet! identity)
        (p/then
         (fn [{:keys [block edit-content saved-block]}]
           (is (= ["edit-input" "aaNEW\nzz"] edit-content))
           (is (= [block "aaNEW\nzz"] saved-block))))
        (p/catch
         (fn [error]
           (is false (str error))))
        (p/finally done))))

(deftest save-code-editor-leaves-another-blocks-editor-alone-test
  (testing "leaving a code block by clicking another block opens that block's editor before the save resolves"
    (async done
      (-> (<save-code-snippet! (fn [_] {:db/id 43 :block/uuid (random-uuid) :block/title "other block"}))
          (p/then
           (fn [{:keys [block edit-content saved-block]}]
             (is (nil? edit-content) "the other block's editor keeps its text")
             (is (= [block "aaNEW\nzz"] saved-block))))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally done)))))

(deftest save-code-editor-creates-missing-export-css-test
  (async done
    (node-fixtures/setup-get-fs!)
    (let [repo "logseq_db_export_css"
          repo-dir (node-path/resolve (test-node-helper/create-tmp-dir))
          export-css-path (node-path/join repo-dir "logseq" "export.css")
          textarea #js {:dataset #js {:v ""}
                        :defaultValue ""
                        :value ".export { color: blue; }"}
          editor #js {:save (fn [])
                      :getTextArea (fn [] textarea)}
          previous-state (state/get-state)]
      (is (not (fs-node/existsSync (node-path/join repo-dir "logseq")))
          "precondition: logseq/export.css and parent dir are missing")
      (state/swap-state! assoc
                         :git/current-repo repo
                         :editor/code-block-context {:config {:file-path export-css-path}
                                                     :state nil
                                                     :editor editor})
      (-> (p/with-redefs [util/electron? (constantly true)
                          state/<invoke-db-worker (fn [& _] (p/resolved nil))
                          ipc/ipc (fn [op _repo path content]
                                    (is (= "writeFile" op))
                                    (fsp/writeFile path content))]
            (code-handler/save-code-editor!))
          (p/then
           (fn [_]
             (is (fs-node/existsSync (node-path/join repo-dir "logseq"))
                 "first save creates missing logseq/ parent dir")
             (is (fs-node/existsSync export-css-path)
                 "first save creates missing export.css")
             (is (= ".export { color: blue; }"
                    (str (fs-node/readFileSync export-css-path))))
             (is (= ".export { color: blue; }" (.-v ^js (.-dataset textarea))))))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally
           (fn []
             (state/replace-state! previous-state)
             (node-fixtures/restore-get-fs!)
             (when (fs-node/existsSync repo-dir)
               (fs-node/rmSync repo-dir #js {:recursive true :force true}))
             (done)))))))
