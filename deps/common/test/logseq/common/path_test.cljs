(ns logseq.common.path-test
  (:require [cljs.test :refer [deftest is testing]]
            [logseq.common.path :as path]))

(deftest filename
  (is (= nil (path/filename "/path/to/dir/")))
  (is (= "file-name" (path/filename "/path/to/dir/file-name")))
  (is (= "file-name" (path/filename "dir/file-name"))))

(deftest split-ext
  (is (= ["some-song" "mp3"] (path/split-ext "some-song.MP3")))
  (is (= ["some-song" ""] (path/split-ext "some-song")))
  (is (= ["some-file.edn" "txt"] (path/split-ext "some-file.edn.txt"))))

(deftest path-join
  (testing "path-join"
    (is (= "foo/bar" (path/path-join "foo" "bar")))
    (is (= "foo/bar" (path/path-join "foo/" "bar")))
    (is (= "foo/bar" (path/path-join nil "foo" "bar"))
        "global dir")
    (is (= "/foo/bar/baz/asdf" (path/path-join "/foo/bar//baz/asdf/quux/..")))
    (is (= "assets:///foo.bar/baz" (path/path-join "assets:///foo.bar" "baz")))
    (is (= "assets:///foo.bar/baz" (path/path-join "assets:///foo.bar/" "baz")))
    (is (= "file:///D:/a.txt" (path/path-join "file://" "D:/a.txt")))
    (is (= "file:///c:/x" (path/path-join "file://" "c:/x")))
    (is (= "//NAS/MyGraph/logseq/config.edn" (path/path-join "//NAS/MyGraph" "logseq/config.edn")))))

(deftest prepend-protocol
  (testing "prepend-protocol"
    (is (= "file:///home/logseq/graph" (path/prepend-protocol "file:" "/home/logseq/graph")))
    (is (= "file:///C:/Graph/pages" (path/prepend-protocol "file:" "C:/Graph/pages")))
    (is (= "file://NAS/MyGraph" (path/prepend-protocol "file:" "//NAS/MyGraph"))
        "Windows UNC URL")))

(deftest file-url-or-path->path
  (testing "file URL paths"
    (is (= "D:/a.txt" (path/file-url-or-path->path "file:///D:/a.txt")))
    (is (= "c:/x" (path/file-url-or-path->path "file:///c:/x")))
    (is (= "//nas/share/x" (path/file-url-or-path->path "file://NAS/share/x")))
    (is (= "D:/a.txt" (path/file-url-or-path->path "file:///D%3A/a.txt")))
    (is (= "/home/admin/a.txt" (path/file-url-or-path->path "file:///home/admin/a.txt")))
    ;; Electron assets:// URLs protect a Windows drive colon as /logseq__colon/
    (is (= "C:/graph/assets/a.txt" (path/file-url-or-path->path "assets:///C/logseq__colon/graph/assets/a.txt")))
    (is (= "/D:/a.txt" (path/file-url-or-path->path "/D:/a.txt")))
    (is (= "/D:\\a.txt" (path/file-url-or-path->path "/D:\\a.txt")))
    (is (= "/home/admin/a.txt" (path/file-url-or-path->path "/home/admin/a.txt")))))

(deftest path-absolute
  (testing "absolute"
    (is (true? (path/absolute? "D:\\sources\\sources.md")))
    (is (true? (path/absolute? "/home/xxx/logseq/test.md")))
    (is (false? (path/absolute? "logseq/test.md")))
    (is (false? (path/absolute? "test.md")))
    (is (false? (path/absolute? "test")))
    (is (false? (path/absolute? "D:test.md")))))

(deftest protocol-url
  (testing "protocol url"
    (is (true? (path/protocol-url? "mailto:help@logseq.com")))
    (is (true? (path/protocol-url? "https://logseq.com")))
    (is (true? (path/protocol-url? "ftp://logseq.com")))
    (is (true? (path/protocol-url? "file:///home/xxx/logseq/test.md")))
    (is (true? (path/protocol-url? "assets:///home/xxx/logseq/test.md")))
    (is (false? (path/protocol-url? "logseq/test.md")))
    (is (false? (path/protocol-url? "test.md")))
    (is (false? (path/protocol-url? "test")))
    (is (false? (path/protocol-url? "D:test.md")))))

(deftest invalid-or-bare-protocol-urls
  (testing "invalid or bare protocol URLs do not crash"
    (is (string? (path/url-to-path "assets://")))
    (is (string? (path/url-to-path "file://")))
    (is (= "assets:///foo" (path/path-join "assets://" "foo")))
    (is (string? (path/path-join "file://" "assets://")))
    (is (string? (path/url-normalize "assets://")))))

(deftest url-to-path-decodes-file-urls
  (testing "no encoding (control)"
    (is (= "/home/admin/a.txt" (path/url-to-path "file:///home/admin/a.txt")))
    (is (= "/home/admin/a.txt" (path/url-to-path "/home/admin/a.txt"))))

  (testing "spaces in directory names"
    (is (= "/Users/me/My Graphs/graph/assets/pic.png"
           (path/url-to-path "file:///Users/me/My Graphs/graph/assets/pic.png"))
        "already-decoded file URL")
    (is (= "/Users/me/My Graphs/graph/assets/pic.png"
           (path/url-to-path "file:///Users/me/My%20Graphs/graph/assets/pic.png"))
        "percent-encoded file URL")
    (is (= "/Users/me/My Graphs/graph/assets/pic.png"
           (path/url-to-path "assets:///Users/me/My Graphs/graph/assets/pic.png"))
        "already-decoded assets URL")
    (is (= "C:/My Graphs/x.png"
           (path/url-to-path "file:///C:/My Graphs/x.png"))
        "Windows drive with space")
    (is (= "C:/My Graphs/x.png"
           (path/url-to-path "file:///C%3A/My%20Graphs/x.png"))
        "Windows encoded drive with space"))

  (testing "non-ASCII directory names"
    (is (= "/Users/jürgen/graph/assets/pic.png"
           (path/url-to-path "file:///Users/jürgen/graph/assets/pic.png"))
        "already-decoded file URL")
    (is (= "/Users/jürgen/graph/assets/pic.png"
           (path/url-to-path "file:///Users/j%C3%BCrgen/graph/assets/pic.png"))
        "percent-encoded file URL")
    (is (= "/Users/jürgen/My Graphs/assets/pic.png"
           (path/url-to-path "file:///Users/jürgen/My Graphs/assets/pic.png"))
        "space and non-ASCII together"))

  (testing "already-decoded filesystem path is unchanged"
    (is (= "/Users/me/My Graphs/a.txt"
           (path/url-to-path "/Users/me/My Graphs/a.txt"))))

  (testing "memory:// LightningFS keys stay percent-encoded"
    (is (= "/My%20Graph/assets"
           (path/url-to-path (path/path-join "memory:///My Graph" "assets"))))
    (is (= "/My%20Graph/assets/photo.png"
           (path/url-to-path (path/path-join "memory:///My Graph" "assets" "photo.png"))))
    (is (= "/Lambda%20RTC/assets"
           (path/url-to-path (path/path-join "memory:///Lambda RTC" "assets")))))

  (testing "literal percent in filename is decoded once"
    (is (= "/docs/Report%23.pdf"
           (path/url-to-path "file:///docs/Report%2523.pdf")))
    (is (= "/docs/Report#.pdf"
           (path/url-to-path "file:///docs/Report%23.pdf")))))
