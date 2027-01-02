(ns frontend.fs.memory-fs-test
  (:require [cljs.test :refer [async deftest is]]
            [frontend.fs.memory-fs :as memory-fs]
            [frontend.fs.protocol :as protocol]
            [goog.object :as gobj]
            [promesa.core :as p]))

(deftest write-file-creates-missing-parent-directories-test
  (async done
    (let [previous (gobj/get js/window "pfs")
          dirs (atom #{"/" "/graph" "/graph/assets"})
          files (atom [])
          parent #(subs % 0 (.lastIndexOf % "/"))]
      ;; Like lightning-fs, mkdir fails when the parent is missing.
      (gobj/set js/window "pfs"
                #js {:stat (fn [dir]
                             (if (@dirs dir)
                               (p/resolved #js {:type "dir"})
                               (p/rejected (js/Error. "ENOENT"))))
                     :mkdir (fn [dir]
                              (if (@dirs (parent dir))
                                (p/resolved (do (swap! dirs conj dir) nil))
                                (p/rejected (js/Error. "ENOENT"))))
                     :writeFile (fn [file _content]
                                  (swap! files conj file)
                                  (p/resolved nil))})
      (-> (protocol/write-file! (memory-fs/->MemoryFs) "repo" "memory:///graph"
                                "assets/storages/my-plugin/a.png" "x" {})
          (p/then (fn [_]
                    (is (contains? @dirs "/graph/assets/storages/my-plugin"))
                    (is (= ["/graph/assets/storages/my-plugin/a.png"] @files))))
          (p/catch (fn [error] (is false (str error))))
          (p/finally (fn []
                       (gobj/set js/window "pfs" previous)
                       (done)))))))
