(ns frontend.components.rtc.indicator-test
  (:require [cljs.test :refer [deftest is]]
            [frontend.components.rtc.indicator :as indicator]))

(deftest asset-transfer-counts-counts-active-uploads-and-downloads
  (is (= {:upload 2
          :download 1}
         (indicator/asset-transfer-counts
          {"upload-1" {:direction :upload :loaded 0 :total 10}
           "upload-2" {:direction :upload :loaded 5 :total 10}
           "upload-done" {:direction :upload :loaded 10 :total 10}
           "download-1" {:direction :download :loaded 1 :total 10}
           "missing-total" {:direction :download :loaded 1}
           "other" {:direction :other :loaded 0 :total 10}}))))

(deftest asset-transfer-counts-treats-compressed-content-length-mismatch-as-active
  (is (= {:upload 0
          :download 1}
         (indicator/asset-transfer-counts
          {"gzip-mismatch" {:direction :download :loaded 3240 :total 38}})))
  (is (= {:upload 0
          :download 0}
         (indicator/asset-transfer-counts
          {"gzip-complete" {:direction :download :loaded 3240 :total 3240}}))))

(deftest asset-status-rows-shows-pending-upload-and-active-transfer-info
  (is (= [{:count 2 :label-key :sync/missing-asset-files}
          {:count 1 :label-key :sync/pending-asset-uploads}
          {:count 1 :label-key :sync/assets-uploading}
          {:count 2 :label-key :sync/assets-downloading}]
         (indicator/asset-status-rows
          {:pending-asset-ops 3
           :missing-asset-upload-files [{:file "assets/missing-1.pdf"}
                                        {:file "assets/missing-2.pdf"}]
           :asset-transfer-counts {:upload 1
                                   :download 2}}))))

(deftest asset-status-rows-hides-zero-counts
  (is (= []
         (indicator/asset-status-rows
          {:pending-asset-ops 0
           :missing-asset-upload-files []
           :asset-transfer-counts {:upload 0
                                   :download 0}}))))

(deftest detail-info-state-is-closed-without-rtc-lock
  (is (= :close
         (:rtc-state (indicator/rtc-state->detail-info {})))))

(deftest indicator-button-class-is-space-separated
  (let [class-name (indicator/indicator-button-class
                    {:online? true
                     :rtc-state :open
                     :pending-local-ops 0
                     :pending-asset-ops 0
                     :pending-server-ops 0})]
    (is (string? class-name))
    (is (not (re-find #"," class-name)))
    (is (= #{"cloud" "on" "idle"}
           (set (.split class-name " "))))))

(deftest indicator-uses-connection-state-when-local-sync-failures-are-recorded
  (let [detail-info (indicator/rtc-state->detail-info {:rtc-lock true :failed-local-ops-count 1})]
    (is (= "cloud on idle" (indicator/indicator-button-class (assoc detail-info :online? true))))
    (is (= "cloud" (indicator/indicator-button-class (assoc detail-info :online? false))))))
