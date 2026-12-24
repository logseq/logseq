(ns frontend.modules.shortcut.config-test
  (:require [cljs.test :refer [deftest is testing]]
            [frontend.modules.shortcut.config :as shortcut-config]
            [frontend.state :as state]))

(defn- published-property-key
  [shortcut-id]
  (let [events* (atom [])]
    (with-redefs [state/pub-event! (fn [event]
                                     (swap! events* conj event))]
      ((get-in shortcut-config/all-built-in-keyboard-shortcuts [shortcut-id :fn]))
      (get-in @events* [0 1 :property-key]))))

(deftest graph-db-save-shortcut-does-not-trigger-legacy-save-event
  (testing "mod+s in db graph sends new save-info event"
    (let [events* (atom [])]
      (with-redefs [state/pub-event! (fn [event]
                                       (swap! events* conj event))]
        ((get-in shortcut-config/all-built-in-keyboard-shortcuts
                 [:graph/db-save :fn]))
        (is (= [[:graph/db-save-shortcut]]
               @events*))))))

(deftest gc-graph-command-is-active-without-developer-mode
  (testing "Graph GC is a normal maintenance command, not load-time developer-mode gated"
    (is (nil? (get-in shortcut-config/all-built-in-keyboard-shortcuts [:dev/gc-graph :inactive])))
    (is (contains? (get @shortcut-config/*config :shortcut.handler/global-non-editing-only)
                   :dev/gc-graph)
        "Command palette can invoke GC without restarting after enabling Developer mode")))

(deftest task-property-shortcuts-use-keyword-idents
  (testing "status, priority, and deadline shortcuts seed built-in property idents"
    (is (= :logseq.property/status
           (published-property-key :editor/add-property-status))
        "p s must use the Status ident, not the title string")
    (is (= :logseq.property/priority
           (published-property-key :editor/add-property-priority))
        "p p must use the Priority ident, not the title string")
    (is (= :logseq.property/deadline
           (published-property-key :editor/add-property-deadline))
        "p d remains the working keyword-ident baseline")))
