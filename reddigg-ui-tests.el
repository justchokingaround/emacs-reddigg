;;; reddigg-ui-tests.el --- Tests for reddigg-ui.el -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Ivan

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; Offline tests for the parts of reddigg-ui that are worth pinning
;; down without a server, a reddit tab or a frame: how a post's image
;; URLs are picked, which larger file sits behind a preview, what the
;; viewer's list of images is and where it starts, which picture I
;; means at point, the gallery counter, the size caps, the clickable
;; header hints, and the one-download-per-URL rule.  Nothing here
;; reaches the network.
;;
;; `reddigg-ui' is loaded on demand rather than at the top of the file:
;; this file must byte-compile in an Emacs that has no package
;; directories (the lint that checks it does), and `reddigg-ui' pulls
;; `promise', `ht' and friends.
;;
;;   emacs -Q --batch -L . -l reddigg-ui-tests.el -f ert-run-tests-batch-and-exit
;;   emacs -Q --batch -L ~/dev/reddigg -l reddigg-ui-tests.el -f ert-run-tests-batch-and-exit
;;
;; With `-L .' and the packages installed, `package-initialize' has to
;; have run; in his config it has.

;;; Code:

(require 'ert)

(defvar reddigg-ui-thumb-dir)
(defvar reddigg-ui-image-width)
(defvar reddigg-ui--inflight)
(defvar reddigg-ui--waiters)
(defvar reddigg-ui--posts)
(defvar reddigg-ui--gal-urls)
(defvar reddigg-ui--gal-index)
(defvar reddigg-ui--post)
(defvar reddigg-ui--img-entries)
(defvar reddigg-ui--img-index)
(defvar reddigg-ui--img-want)

(declare-function reddigg-ui--age "reddigg-ui" (epoch))
(declare-function reddigg-ui--animate "reddigg-ui" (img pos))
(declare-function reddigg-ui--ensure-file "reddigg-ui" (url then))
(declare-function reddigg-ui--format-body "reddigg-ui" (text))
(declare-function reddigg-ui--gallery-label "reddigg-ui" ())
(declare-function reddigg-ui--gallery-urls "reddigg-ui" (post))
(declare-function reddigg-ui--hints "reddigg-ui" (&rest pairs))
(declare-function reddigg-ui--image-caps "reddigg-ui" (win zoom fit))
(declare-function reddigg-ui--image-context "reddigg-ui" (post &optional url))
(declare-function reddigg-ui--image-entries "reddigg-ui" (post))
(declare-function reddigg-ui--image-full-p "reddigg-ui" (url))
(declare-function reddigg-ui--image-url-p "reddigg-ui" (url))
(declare-function reddigg-ui--image-wants-original-p "reddigg-ui" ())
(declare-function reddigg-ui--num "reddigg-ui" (n))
(declare-function reddigg-ui--original-url "reddigg-ui" (post url))
(declare-function reddigg-ui--picture-at-point "reddigg-ui" ())
(declare-function reddigg-ui--post-image-urls "reddigg-ui" (post))
(declare-function reddigg-ui--prefetch "reddigg-ui" (url))
(declare-function reddigg-ui--same-post-p "reddigg-ui" (a b))
(declare-function reddigg-ui-list-mode "reddigg-ui" ())
(declare-function reddigg-ui-post-mode "reddigg-ui" ())

(defun reddigg-ui-tests--require ()
  "Load the code under test."
  (require 'reddigg-ui))

;;;; fixtures

(defun reddigg-ui-tests--ht (&rest keys)
  "A hash table from the KEYS in pairs."
  (let ((h (make-hash-table :test 'equal)))
    (while keys (puthash (pop keys) (pop keys) h))
    h))

(defun reddigg-ui-tests--res (width)
  "A reddit preview resolution of WIDTH."
  (reddigg-ui-tests--ht "url" (format "https://preview.redd.it/x.png?width=%d" width)
                        "width" width "height" width))

(defun reddigg-ui-tests--post (id url resolutions)
  "A reddit post ID whose link is URL, with preview RESOLUTIONS."
  (reddigg-ui-tests--ht
   "id" id "title" (format "post %s" id) "url" url "is_gallery" nil
   "preview" (reddigg-ui-tests--ht
              "images" (vector (reddigg-ui-tests--ht
                                "resolutions" (vconcat resolutions)
                                "source" (reddigg-ui-tests--ht
                                          "url" "https://preview.redd.it/source.png"))))))

;;;; picking what to fetch

(ert-deftest reddigg-ui-tests-image-url-p ()
  (reddigg-ui-tests--require)
  (should (reddigg-ui--image-url-p "https://i.redd.it/a.jpg"))
  (should (reddigg-ui--image-url-p "https://preview.redd.it/a.png?width=640&s=x"))
  (should-not (reddigg-ui--image-url-p "https://www.reddit.com/r/x"))
  (should-not (reddigg-ui--image-url-p nil)))

(ert-deftest reddigg-ui-tests-post-image-prefers-preview ()
  "A post's own link is the original; the preview is what to fetch."
  (reddigg-ui-tests--require)
  (let ((post (reddigg-ui-tests--post "t1" "https://i.redd.it/t1.jpg"
                                      (list (reddigg-ui-tests--res 320)
                                            (reddigg-ui-tests--res 1080)))))
    (should (equal (reddigg-ui--post-image-urls post)
                   '("https://preview.redd.it/x.png?width=1080")))))

(ert-deftest reddigg-ui-tests-post-image-widest-preview-under-the-cap ()
  "The widest preview at or under `reddigg-ui-image-width', else the smallest."
  (reddigg-ui-tests--require)
  (let ((reddigg-ui-image-width 640)
        (post (reddigg-ui-tests--post "t2" "https://i.redd.it/t2.jpg"
                                      (list (reddigg-ui-tests--res 320)
                                            (reddigg-ui-tests--res 1080)))))
    (should (equal (reddigg-ui--post-image-urls post)
                   '("https://preview.redd.it/x.png?width=320")))))

(ert-deftest reddigg-ui-tests-post-image-without-preview ()
  "A link with no preview is used as it is; a self post has no image."
  (reddigg-ui-tests--require)
  (let ((post (reddigg-ui-tests--ht "id" "t3" "is_gallery" nil
                                     "url" "https://i.imgur.com/a.png"
                                     "preview" nil)))
    (should (equal (reddigg-ui--post-image-urls post)
                   '("https://i.imgur.com/a.png"))))
  (should-not (reddigg-ui--post-image-urls
               (reddigg-ui-tests--ht "id" "t4" "is_gallery" nil
                                      "is_self" t "url" "https://reddit.com/x"
                                      "preview" nil))))

(ert-deftest reddigg-ui-tests-gallery-prefers-preview-and-keeps-gifs ()
  "Gallery items come from `media_metadata': a preview, or the gif."
  (reddigg-ui-tests--require)
  (let* ((reddigg-ui-image-width 1080)
         (still (reddigg-ui-tests--ht
                 "e" "Image"
                 "p" (vector (reddigg-ui-tests--ht "u" "https://preview.redd.it/a-640.png" "x" 640)
                             (reddigg-ui-tests--ht "u" "https://preview.redd.it/a-2000.png" "x" 2000))
                 "s" (reddigg-ui-tests--ht "u" "https://i.redd.it/a.png")))
         (moving (reddigg-ui-tests--ht
                  "e" "AnimatedImage"
                  "p" (vector (reddigg-ui-tests--ht "u" "https://preview.redd.it/b-640.png" "x" 640))
                  "s" (reddigg-ui-tests--ht "gif" "https://i.redd.it/b.gif"
                                             "u" "https://i.redd.it/b.png")))
         (post (reddigg-ui-tests--ht
                "id" "g1"
                "gallery_data" (reddigg-ui-tests--ht
                                "items" (vector (reddigg-ui-tests--ht "media_id" "a")
                                                (reddigg-ui-tests--ht "media_id" "b")))
                "media_metadata" (reddigg-ui-tests--ht "a" still "b" moving))))
    (should (equal (reddigg-ui--gallery-urls post)
                   '("https://preview.redd.it/a-640.png" "https://i.redd.it/b.gif")))))

(ert-deftest reddigg-ui-tests-gallery-without-metadata ()
  "Without `media_metadata', reddigg.el's own gallery links are kept."
  (reddigg-ui-tests--require)
  (should-not (reddigg-ui--gallery-urls (reddigg-ui-tests--ht "id" "g2"))))

;;;; the viewer's list of images

(ert-deftest reddigg-ui-tests-same-post-p ()
  (reddigg-ui-tests--require)
  (let ((a (reddigg-ui-tests--ht "id" "x1"))
        (b (reddigg-ui-tests--ht "id" "x1"))
        (c (reddigg-ui-tests--ht "id" "x2")))
    (should (reddigg-ui--same-post-p a b))
    (should-not (reddigg-ui--same-post-p a c))
    (should-not (reddigg-ui--same-post-p a nil))))

(ert-deftest reddigg-ui-tests-image-context-by-id ()
  "A post's copy of the JSON still matches its listing entry, and the
rest of the listing's pictures follow it."
  (reddigg-ui-tests--require)
  (with-temp-buffer
    (reddigg-ui-list-mode)
    (let* ((p1 (reddigg-ui-tests--post "a" "https://i.redd.it/a.jpg"
                                       (list (reddigg-ui-tests--res 640))))
           (p2 (reddigg-ui-tests--post "b" "https://i.redd.it/b.jpg"
                                       (list (reddigg-ui-tests--res 640))))
           (p3 (reddigg-ui-tests--post "c" "https://i.redd.it/c.jpg"
                                       (list (reddigg-ui-tests--res 640))))
           (copy (reddigg-ui-tests--post "b" "https://i.redd.it/b.jpg"
                                         (list (reddigg-ui-tests--res 640)))))
      (setq reddigg-ui--posts (list p1 p2 p3))
      (let ((ctx (reddigg-ui--image-context copy)))
        (should (= (length (car ctx)) 3))
        (should (= (cdr ctx) 1))
        (should (reddigg-ui--same-post-p (nth 1 (nth (cdr ctx) (car ctx))) copy))))))

(ert-deftest reddigg-ui-tests-image-context-elsewhere ()
  "A post that is not in the listing only gets its own images."
  (reddigg-ui-tests--require)
  (with-temp-buffer
    (reddigg-ui-list-mode)
    (let ((p1 (reddigg-ui-tests--post "a" "https://i.redd.it/a.jpg"
                                      (list (reddigg-ui-tests--res 640))))
          (other (reddigg-ui-tests--post "z" "https://i.redd.it/z.jpg"
                                         (list (reddigg-ui-tests--res 640)))))
      (setq reddigg-ui--posts (list p1))
      (let ((ctx (reddigg-ui--image-context other)))
        (should (= (length (car ctx)) 1))
        (should (= (cdr ctx) 0))))))

;;;; originals: what the viewer fetches when asked for natural size

(ert-deftest reddigg-ui-tests-original-url-direct ()
  "The post's own link is the original behind the preview."
  (reddigg-ui-tests--require)
  (let ((post (reddigg-ui-tests--post "t1" "https://i.redd.it/t1.jpg"
                                      (list (reddigg-ui-tests--res 320)
                                            (reddigg-ui-tests--res 1080)))))
    (should (equal (reddigg-ui--original-url
                    post "https://preview.redd.it/x.png?width=1080")
                   "https://i.redd.it/t1.jpg"))
    ;; And the other way round: a post whose link is not an image keeps
    ;; reddit's own source as the bigger file.
    (let ((page (reddigg-ui-tests--ht
                 "id" "t5" "is_gallery" nil "url" "https://example.com/a"
                 "preview" (reddigg-ui-tests--ht
                            "images" (vector (reddigg-ui-tests--ht
                                              "resolutions" (vector (reddigg-ui-tests--res 640))
                                              "source" (reddigg-ui-tests--ht
                                                        "url" "https://preview.redd.it/src.png")))))))
      (should (equal (reddigg-ui--original-url
                      page "https://preview.redd.it/x.png?width=640")
                     "https://preview.redd.it/src.png")))))

(ert-deftest reddigg-ui-tests-original-url-gallery ()
  "A gallery's original is the i.redd.it file; a gif already is its own."
  (reddigg-ui-tests--require)
  (let* ((still (reddigg-ui-tests--ht
                 "m" "image/png"
                 "e" "Image"
                 "p" (vector (reddigg-ui-tests--ht "u" "https://preview.redd.it/a-640.png" "x" 640))
                 "s" (reddigg-ui-tests--ht "u" "https://i.redd.it/a.png")))
         (moving (reddigg-ui-tests--ht
                  "m" "image/gif"
                  "e" "AnimatedImage"
                  "p" (vector (reddigg-ui-tests--ht "u" "https://preview.redd.it/b-640.png" "x" 640))
                  "s" (reddigg-ui-tests--ht "gif" "https://i.redd.it/b.gif"
                                             "u" "https://i.redd.it/b.png")))
         (post (reddigg-ui-tests--ht
                "id" "g1"
                "is_gallery" t
                "gallery_data" (reddigg-ui-tests--ht
                                "items" (vector (reddigg-ui-tests--ht "media_id" "a")
                                                (reddigg-ui-tests--ht "media_id" "b")))
                "media_metadata" (reddigg-ui-tests--ht "a" still "b" moving))))
    (should (equal (reddigg-ui--original-url post "https://preview.redd.it/a-640.png")
                   "https://i.redd.it/a.png"))
    ;; The gif source is the biggest file reddit has for that item.
    (should-not (reddigg-ui--original-url post "https://i.redd.it/b.gif"))))

(ert-deftest reddigg-ui-tests-original-url-elsewhere ()
  "A picture the post does not own has no original here, and neither
has one that is already the biggest."
  (reddigg-ui-tests--require)
  (let ((post (reddigg-ui-tests--post "t6" "https://i.redd.it/t6.jpg"
                                      (list (reddigg-ui-tests--res 640)))))
    (should-not (reddigg-ui--original-url post "https://i.redd.it/zzz.jpg"))
    (should-not (reddigg-ui--original-url post nil))
    (should-not (reddigg-ui--original-url nil "https://i.redd.it/t6.jpg"))))

(ert-deftest reddigg-ui-tests-image-entries-carry-the-original ()
  (reddigg-ui-tests--require)
  (let* ((post (reddigg-ui-tests--post "t7" "https://i.redd.it/t7.jpg"
                                       (list (reddigg-ui-tests--res 1080))))
         (entry (car (reddigg-ui--image-entries post))))
    (should (= (length entry) 4))
    (should (equal (nth 0 entry) "https://preview.redd.it/x.png?width=1080"))
    (should (eq (nth 1 entry) post))
    (should (= (nth 2 entry) 1))
    (should (equal (nth 3 entry) "https://i.redd.it/t7.jpg"))))

(ert-deftest reddigg-ui-tests-image-context-starts-at-a-link ()
  "A picture linked in a comment is walked with the post's own, and a
link with no post behind it is walked alone."
  (reddigg-ui-tests--require)
  (with-temp-buffer
    (reddigg-ui-list-mode)
    (let* ((p1 (reddigg-ui-tests--post "a" "https://i.redd.it/a.jpg"
                                       (list (reddigg-ui-tests--res 640))))
           (p2 (reddigg-ui-tests--post "b" "https://i.redd.it/b.jpg"
                                       (list (reddigg-ui-tests--res 640))))
           (link "https://i.redd.it/in-a-comment.jpg"))
      (setq reddigg-ui--posts (list p1 p2))
      (let ((ctx (reddigg-ui--image-context p2 link)))
        (should (= (length (car ctx)) 3))
        (should (= (cdr ctx) 1))
        (should (equal (nth 0 (nth (cdr ctx) (car ctx))) link))))
    (let ((ctx (reddigg-ui--image-context nil "https://i.redd.it/alone.jpg")))
      (should (= (length (car ctx)) 1))
      (should (= (cdr ctx) 0))
      (should (equal (nth 0 (car (car ctx))) "https://i.redd.it/alone.jpg")))))

(ert-deftest reddigg-ui-tests-picture-at-point ()
  "I takes an image URL at point, the gallery image on show, or the
post's own picture; a link that is not an image means none of them."
  (reddigg-ui-tests--require)
  (let ((post (reddigg-ui-tests--post "t8" "https://i.redd.it/t8.jpg"
                                      (list (reddigg-ui-tests--res 640)))))
    (with-temp-buffer
      (reddigg-ui-post-mode)
      (setq reddigg-ui--post post
            reddigg-ui--gal-urls '("https://preview.redd.it/one.png"
                                  "https://preview.redd.it/two.png")
            reddigg-ui--gal-index 1)
      (let ((inhibit-read-only t))
        (insert "see https://i.redd.it/in-a-comment.jpg for it\n")
        (insert "or https://www.youtube.com/watch?v=x\n")
        (insert "plain words\n"))
      (goto-char (point-min))
      (search-forward "redd.it/in-a-comment")
      (should (equal (cdr (reddigg-ui--picture-at-point))
                     "https://i.redd.it/in-a-comment.jpg"))
      (should (eq (car (reddigg-ui--picture-at-point)) post))
      (goto-char (point-min))
      (search-forward "youtube")
      (should-not (cdr (reddigg-ui--picture-at-point)))
      ;; Nowhere near a link: the post's own picture.
      (goto-char (point-min))
      (search-forward "plain")
      (should (equal (cdr (reddigg-ui--picture-at-point))
                     "https://preview.redd.it/x.png?width=640"))
      ;; The image cell and its counter mean the gallery image on show.
      (let ((inhibit-read-only t))
        (insert "\n")
        (let ((beg (point)))
          (insert "x")
          (put-text-property beg (1+ beg) 'reddigg-ui-image t)))
      (goto-char (1- (point)))
      (should (equal (cdr (reddigg-ui--picture-at-point))
                     "https://preview.redd.it/two.png")))
    (with-temp-buffer
      (insert "https://i.redd.it/no-post.jpg")
      (goto-char 5)
      (let ((here (reddigg-ui--picture-at-point)))
        (should-not (car here))
        (should (equal (cdr here) "https://i.redd.it/no-post.jpg"))))))

(ert-deftest reddigg-ui-tests-image-wants-original ()
  "Only an entry with a bigger version, and only until it is asked for."
  (reddigg-ui-tests--require)
  (let ((post (reddigg-ui-tests--post "t9" "https://i.redd.it/t9.jpg"
                                      (list (reddigg-ui-tests--res 640)))))
    (with-temp-buffer
      (setq reddigg-ui--img-entries (list (list "p" post 1 "o") (list "q" post 1 nil))
            reddigg-ui--img-index 0
            reddigg-ui--img-want (make-hash-table :test 'equal))
      (should (reddigg-ui--image-wants-original-p))
      (puthash "p" t reddigg-ui--img-want)
      (should-not (reddigg-ui--image-wants-original-p))
      (should (reddigg-ui--image-full-p "p"))
      (setq reddigg-ui--img-index 1)
      (should-not (reddigg-ui--image-wants-original-p))
      (should-not (reddigg-ui--image-full-p "q")))))

(ert-deftest reddigg-ui-tests-gallery-label ()
  (reddigg-ui-tests--require)
  (with-temp-buffer
    (setq reddigg-ui--gal-urls '("a" "b" "c" "d") reddigg-ui--gal-index 1)
    (should (equal (reddigg-ui--gallery-label) "2/4 · RET view · [ ] cycle"))
    (setq reddigg-ui--gal-urls '("a") reddigg-ui--gal-index 0)
    (should (equal (reddigg-ui--gallery-label) "RET view"))))

;;;; size and look

(ert-deftest reddigg-ui-tests-image-caps ()
  (reddigg-ui-tests--require)
  (let ((win (selected-window)))
    (should (equal (reddigg-ui--image-caps win 1.0 t)
                   (cons (window-body-width win t)
                         (window-body-height win t))))
    (should (equal (reddigg-ui--image-caps win 2.0 t)
                   (cons (* 2 (window-body-width win t))
                         (* 2 (window-body-height win t)))))
    (should-not (reddigg-ui--image-caps win 1.0 nil))))

(ert-deftest reddigg-ui-tests-hints-are-clickable ()
  (reddigg-ui-tests--require)
  (let* ((s (reddigg-ui--hints (cons "q back" #'ignore)))
         (map (get-text-property 0 'local-map s)))
    (should (keymapp map))
    (should (eq (lookup-key map [header-line mouse-1]) #'ignore))
    (should (equal (substring-no-properties s) "q back"))))

(ert-deftest reddigg-ui-tests-animate-non-image ()
  "Anything that is not an image passes through untouched."
  (reddigg-ui-tests--require)
  (should-not (reddigg-ui--animate nil 1))
  (should (equal (reddigg-ui--animate "not an image" 1) "not an image")))

;;;; downloads: one per URL

(ert-deftest reddigg-ui-tests-ensure-file-existing ()
  "A file already on disk is handed over at once, without a request."
  (reddigg-ui-tests--require)
  (let* ((reddigg-ui-thumb-dir (make-temp-file "reddigg-thumbs" t))
         (url "https://example.invalid/x.png")
         (file (expand-file-name (md5 url) reddigg-ui-thumb-dir))
         (calls nil))
    (unwind-protect
        (progn
          (with-temp-file file (insert "bytes"))
          (reddigg-ui--ensure-file url (lambda (ok) (push ok calls)))
          (reddigg-ui--ensure-file url (lambda (ok) (push ok calls)))
          (should (equal calls '(t t)))
          (reddigg-ui--prefetch url)
          (should-not (gethash url reddigg-ui--inflight)))
      (delete-directory reddigg-ui-thumb-dir t))))

(ert-deftest reddigg-ui-tests-ensure-file-one-request ()
  "While a URL is in flight, later callers wait instead of asking again."
  (reddigg-ui-tests--require)
  (let* ((reddigg-ui-thumb-dir (make-temp-file "reddigg-thumbs" t))
         (url "https://example.invalid/y.png")
         (calls nil))
    (unwind-protect
        (progn
          (puthash url t reddigg-ui--inflight)
          (reddigg-ui--ensure-file url (lambda (ok) (push ok calls)))
          (reddigg-ui--ensure-file url (lambda (ok) (push ok calls)))
          (should-not calls)
          (should (= (length (gethash url reddigg-ui--waiters)) 2)))
      (remhash url reddigg-ui--inflight)
      (remhash url reddigg-ui--waiters)
      (delete-directory reddigg-ui-thumb-dir t))))

;;;; text

(ert-deftest reddigg-ui-tests-format-body ()
  (reddigg-ui-tests--require)
  (let ((quote-face (get-text-property 0 'face (reddigg-ui--format-body "> quoted")))
        (code-face (get-text-property 2 'face (reddigg-ui--format-body "a `b` c")))
        (plain (reddigg-ui--format-body "just text")))
    (should (eq quote-face 'reddigg-ui-quote))
    (should (eq code-face 'reddigg-ui-code))
    (should (equal plain "just text"))))

(ert-deftest reddigg-ui-tests-numbers ()
  (reddigg-ui-tests--require)
  (should (equal (reddigg-ui--num 999) "999"))
  (should (equal (reddigg-ui--num 1500) "1.5k"))
  (should (equal (reddigg-ui--num 12345) "12k"))
  (should (equal (reddigg-ui--num nil) "-"))
  (should (equal (reddigg-ui--age nil) "?")))

(provide 'reddigg-ui-tests)
;;; reddigg-ui-tests.el ends here
