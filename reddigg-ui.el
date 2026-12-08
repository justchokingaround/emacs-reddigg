;;; reddigg-ui.el --- Modeless reader UI for reddigg -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Ivan
;; Package-Requires: ((emacs "29.1") (ht "2.3"))

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; Replaces reddigg's three org buffers with plain buffers that have
;; their own single-letter keymap (no org markup, no elisp links):
;;
;;   home      your account's subscriptions (cached) with their icons
;;   listing   one sub (or the front page): a thumbnail, the title and
;;             score / author / age / comments per post; sort and scope
;;             keys, "load more", seen posts dimmed or hidden
;;   post      the post with its image, then the comment tree with TAB
;;             folding and working "more replies"; it takes the WHOLE
;;             FRAME while you read it and n/p walk the listing's posts
;;   image     the full-frame viewer: fit to the window, n/p through the
;;             gallery and then the listing's pictures, zoom, gifs
;;   peek      a side pane with the image of the row at point, opened
;;             with i and following the listing as it moves
;;
;; The transport is reddigg.el's server chain (`reddigg-server-url', the
;; token file, the userscript in a logged-in tab); requests are async so
;; a slow tab never freezes Emacs.  Images and thumbnails come straight
;; from reddit's CDN (the signed preview URLs work without the tab, no
;; server action needed) and are cached on disk.
;;
;; Keys -- xah-fly-keys' motion letters always move here ("xah-fly-keys'
;; motion letters" below): h n g r d s t c do what the config's
;; `reddigg-ui-motion-keys' says, and what a page had on one of them
;; moves to its capital, else M-letter.  n/p next/previous row (with the
;; pane open: the next row that has a picture), RET open, q or l back
;; (closes the pane first), G reload, M-h home, v play the video in mpv,
;; V save that video, o browser, w copy the reddit link (in a post, of
;; the comment at point), W copy the picture's URL, S save the picture
;; (M-s in a listing, where S sorts), u the author's page, U the page
;; of a user you name, i peek the image, I view it, ? keys.  Listing: S
;; sort, T scope, > more posts, H hide seen.  Post: TAB folds a comment
;; thread, S-TAB unfolds/refolds all, [ ] walk a gallery, RET views the
;; image at point, loads "+N more replies" or follows a link, n/p walk
;; the posts of the listing.  I views the picture at point from anywhere
;; (an image cell, an image URL in a comment, a row); Viewer: arrows
;; image, f fit or natural size (natural fetches the original), +/- zoom,
;; 0 reset, H/N/C/T pan, G gif play/pause, o browser, w the post's link,
;; W the picture's URL, S save it, v mpv, q puts the frame back.  User
;; page: a listing of their submitted posts, M-t switches to their
;; comments, O opens the profile in the browser.  Mouse: click a row, a
;; thumbnail, a link, an author or a header hint.
;;
;; Saving -- S (M-s in a listing) asks for a path (prefilled under
;; `reddigg-ui-save-image-dir') and writes the ORIGINAL behind the
;; preview on screen, so the file is not the 1080 ladder.  C-u S saves
;; every picture of the post into one directory.  V does the same for
;; the video through yt-dlp on reddit's DASH manifest, sound included
;; (the HLS playlist answers 403 and the CMAF `fallback_url' has no
;; audio track).
;;
;; Users -- the author on a row, in a post header, on a comment or in the
;; viewer opens as a listing: /user/NAME/submitted.json, or /comments.json
;; with t.  User listings take `?sort=' and `?t=' as QUERY parameters,
;; unlike a sub's (which needs a `/top.json' path segment).  Their
;; children are mixed kinds, so comments get a row of their own (the body
;; as the title, the thread it answers as the meta) and RET opens that
;; thread.
;;
;; Read state: opened posts and every comment shown are written to
;; `reddigg-ui-seen-file'; seen posts are dimmed in listings (H hides
;; them) and, in a post read before, comments that are new since then
;; start with a *.
;;
;; Not here yet (see the notes file): voting, replying, editing,
;; submitting, search, saved, inbox.  Row thumbnails are
;; still images even for gifs (an animated strip of forty gifs is a
;; redisplay cost nobody wants); the gif animates in the post, the pane
;; and the viewer.

;;; Code:

(require 'reddigg)
(require 'ht)
(require 'subr-x)
(require 'seq)
(require 'cl-lib)
(require 'url)
(require 'goto-addr)
(require 'text-property-search)
;; For `image-scroll-*' (pixel panning) and `image-animate'.
(require 'image-mode)

(declare-function reddigg--normalize-thing "reddigg")
(declare-function reddigg--nest-things "reddigg")
(declare-function reddigg--gallery-urls "reddigg")

(defgroup reddigg-ui nil "Modeless reddit reader." :group 'reddigg)

(defcustom reddigg-ui-pinned '("popular" "all")
  "Subs shown at the top of the home page, above the subscriptions."
  :type '(repeat string))

(defcustom reddigg-ui-cache-file
  (expand-file-name "reddigg/subs.eld"
                    (or (getenv "XDG_CACHE_HOME") "~/.cache"))
  "Where the account's subscription list is cached."
  :type 'file)

(defcustom reddigg-ui-cache-ttl (* 24 3600)
  "Seconds the cached subscription list stays fresh."
  :type 'integer)

(defcustom reddigg-ui-thumb-dir
  (expand-file-name "reddigg/thumbs"
                    (or (getenv "XDG_CACHE_HOME") "~/.cache"))
  "Where post thumbnails and sub icons are cached, one file per URL."
  :type 'directory)

(defcustom reddigg-ui-seen-file
  (expand-file-name "~/org/.reddigg-seen")
  "File of seen post and comment ids, one per line (append-only)."
  :type 'file)

(defcustom reddigg-ui-limit 40 "Posts per listing page." :type 'integer)

(defcustom reddigg-ui-thumb-width 140
  "Pixel width of a row's thumbnail cell."
  :type 'integer)

(defcustom reddigg-ui-thumb-height 100
  "Pixel height of a row's empty thumbnail cell."
  :type 'integer)

(defcustom reddigg-ui-thumb-gap 10
  "Pixels between a row's thumbnail and its text."
  :type 'integer)

(defcustom reddigg-ui-image-width 1080
  "Largest preview resolution fetched for a post's image.
Reddit serves 108, 216, 320, 640, 960 and 1080 wide previews beside the
original: the original of a phone photo is several megabytes and ten
times the screen, so it is only used when there is no preview at all."
  :type 'integer)

(defcustom reddigg-ui-icon-size 20
  "Pixel size of the sub icons on the home page."
  :type 'integer)

(defcustom reddigg-ui-player-function #'reddigg-ui--mpv
  "Function called with a URL to play a video."
  :type 'function)

(defcustom reddigg-ui-save-image-dir "~/pix/reddit/"
  "Directory the prompt for saving a picture starts in."
  :type 'directory)

(defcustom reddigg-ui-save-video-dir "~/vids/reddit/"
  "Directory the prompt for saving a video starts in."
  :type 'directory)

(defcustom reddigg-ui-yt-dlp "yt-dlp"
  "Program that downloads a video for `reddigg-ui-save-video'."
  :type 'string)

;;;; faces
;;
;; Plain, theme-following defaults; ~/.emacs.d/modules/11-apps.el repaints
;; them in the cyberpunk palette for the kiroshi themes.

(defface reddigg-ui-title '((t :inherit bold)) "Post title.")
(defface reddigg-ui-seen '((t :inherit shadow)) "Title of an already read post.")
(defface reddigg-ui-meta '((t :inherit shadow)) "Score, author, age, counts.")
(defface reddigg-ui-sub '((t :inherit font-lock-keyword-face)) "Sub names.")
(defface reddigg-ui-author '((t :inherit font-lock-function-name-face)) "Authors.")
(defface reddigg-ui-score '((t :inherit font-lock-string-face)) "Scores.")
(defface reddigg-ui-new '((t :inherit warning)) "New comment marker.")
(defface reddigg-ui-quote '((t :inherit font-lock-comment-face :slant italic)) "Quotes.")
(defface reddigg-ui-code '((t :inherit fixed-pitch :background "gray20")) "Code.")
(defface reddigg-ui-heading '((t :inherit (bold font-lock-type-face))) "Headings.")
(defface reddigg-ui-media '((t :inherit font-lock-constant-face)) "Media tags and keys.")
(defface reddigg-ui-thumb
  '((t :background "gray15" :box (:line-width 1 :color "gray30")))
  "Empty thumbnail cell.")
(defface reddigg-ui-icon '((t :background "gray15")) "Sub icon cell.")
(defface reddigg-ui-rule '((t :inherit shadow :strike-through t)) "Rules and separators.")
(defface reddigg-ui-header '((t :inherit bold)) "Header line of a page.")
(defface reddigg-ui-header-dim '((t :inherit shadow)) "Header line's hints.")
(defface reddigg-ui-bar-1 '((t :inherit outline-1)) "Thread depth bar.")
(defface reddigg-ui-bar-2 '((t :inherit outline-2)) "Thread depth bar.")
(defface reddigg-ui-bar-3 '((t :inherit outline-3)) "Thread depth bar.")
(defface reddigg-ui-bar-4 '((t :inherit outline-4)) "Thread depth bar.")

;;;; small helpers

(defun reddigg-ui--age (epoch)
  "Short age string for EPOCH seconds."
  (if (not (numberp epoch)) "?"
    (let ((d (max 0 (- (float-time) epoch))))
      (cond ((< d 3600) (format "%dm" (/ d 60)))
            ((< d 86400) (format "%dh" (/ d 3600)))
            ((< d (* 30 86400)) (format "%dd" (/ d 86400)))
            ((< d (* 365 86400)) (format "%dmo" (/ d (* 30 86400))))
            (t (format "%dy" (/ d (* 365 86400))))))))

(defun reddigg-ui--num (n)
  "Compact number string for N."
  (cond ((not (numberp n)) "-")
        ((>= n 10000) (format "%dk" (/ n 1000)))
        ((>= n 1000) (format "%.1fk" (/ n 1000.0)))
        (t (number-to-string n))))

(defun reddigg-ui--duration (secs)
  "m:ss for SECS."
  (if (numberp secs) (format "%d:%02d" (/ secs 60) (% secs 60)) ""))

(defun reddigg-ui--get-in (obj &rest keys)
  "Walk hash tables and vectors in OBJ by KEYS (strings or integers)."
  (dolist (k keys obj)
    (setq obj (cond ((null obj) nil)
                    ((and (hash-table-p obj) (stringp k)) (gethash k obj))
                    ((and (vectorp obj) (integerp k) (< k (length obj))) (aref obj k))
                    (t nil)))))

(defun reddigg-ui--list (v) "Vector V as a list." (append v nil))

(defun reddigg-ui--px (n)
  "A space that is N pixels wide."
  (propertize " " 'display (list 'space :width (list (max 1 (round n))))))

(defun reddigg-ui--text-column ()
  "Pixel x where a row's text starts."
  (+ reddigg-ui-thumb-width reddigg-ui-thumb-gap))

;;;; seen state

(defvar reddigg-ui--seen nil "Hash table of seen ids, loaded lazily.")

(defun reddigg-ui--seen-table ()
  (or reddigg-ui--seen
      (setq reddigg-ui--seen
            (let ((h (make-hash-table :test 'equal))
                  (f (expand-file-name reddigg-ui-seen-file)))
              (when (file-readable-p f)
                (with-temp-buffer
                  (insert-file-contents f)
                  (dolist (l (split-string (buffer-string) "\n" t)) (puthash l t h))))
              h))))

(defun reddigg-ui--seen-p (id) (and id (gethash id (reddigg-ui--seen-table))))

(defun reddigg-ui--mark-seen (ids)
  "Remember IDS as seen, appending the new ones to the file."
  (let (new)
    (dolist (id ids)
      (when (and id (not (reddigg-ui--seen-p id)))
        (puthash id t (reddigg-ui--seen-table))
        (push id new)))
    (when new
      (let ((f (expand-file-name reddigg-ui-seen-file)))
        (make-directory (file-name-directory f) t)
        (write-region (concat (mapconcat #'identity (nreverse new) "\n") "\n")
                      nil f 'append 'quiet)))))

;;;; transport

(defun reddigg-ui--get (path ok &optional fail)
  "Fetch reddit PATH through the server, async.
Call OK with the result, or FAIL with a message string."
  (let* ((url (format "%s/get?path=%s" reddigg-server-url (url-hexify-string path)))
         (url-request-method "GET")
         (url-request-extra-headers `(("X-Bridge-Token" . ,(reddigg--token))))
         (fail (or fail (lambda (m) (message "reddigg: %s" m))))
         (done nil) timer buf)
    (setq buf
          (url-retrieve
           url
           (lambda (status)
             (unless done
               (setq done t)
               (when timer (cancel-timer timer))
               (let ((resp (current-buffer)) result err)
                 (goto-char (point-min))
                 (let* ((code (and (looking-at "HTTP/[0-9.]+ \\([0-9]+\\)")
                                   (string-to-number (match-string 1))))
                        (data (and (re-search-forward "\r?\n\r?\n" nil t)
                                   (ignore-errors
                                     (reddigg--parse-json-string
                                      (decode-coding-string
                                       (buffer-substring-no-properties (point) (point-max))
                                       'utf-8))))))
                   (if (and code (<= 200 code 299) (hash-table-p data))
                       (setq result (gethash "result" data))
                     (setq err (or (and (hash-table-p data) (gethash "error" data))
                                   (plist-get status :error)
                                   (format "HTTP %s from server" (or code "?"))))))
                 (kill-buffer resp)
                 (condition-case e
                     (if err (funcall fail (format "%s" err)) (funcall ok result))
                   (error (message "reddigg: %s" (error-message-string e)))))))
           nil t t))
    (setq timer
          (run-at-time reddigg-request-timeout nil
                       (lambda ()
                         (unless done
                           (setq done t)
                           (when (buffer-live-p buf)
                             (let ((p (get-buffer-process buf))) (when p (delete-process p)))
                             (kill-buffer buf))
                           (funcall fail "request timed out")))))
    buf))

;;;; image cache
;;
;; Reddit's CDN answers these signed URLs without the browser tab, so
;; thumbnails, icons and the post's picture are fetched here directly.
;; The bytes are kept on disk under `reddigg-ui-thumb-dir' (one file per
;; URL, named by its md5) so a reload or a restart shows them at once.

(defvar reddigg-ui--image-mem (make-hash-table :test 'equal) "URL -> image.")

(defun reddigg-ui--image-file (url)
  (expand-file-name (md5 url) reddigg-ui-thumb-dir))

(defun reddigg-ui--make-image (file &rest props)
  "An image from FILE with PROPS (`:max-width' / `:max-height'), or nil.
Never signals: a file Emacs cannot decode (a truncated download, an HTML
error page) gives nil, not an error out of a process filter."
  (condition-case nil
      ;; Decode here, not during redisplay, and with headroom over
      ;; `max-image-size': a 4000x6000 original is more than ten screens
      ;; tall, and scaling it twice (Emacs' own clamp, then our
      ;; :max-width) came back as a 30x30 picture.
      (let ((max-image-size (max max-image-size 100.0))
            ;; Decode against a graphical frame: measuring on a text
            ;; frame reports the natural size and caches it, and the
            ;; picture is then shown unscaled.
            (frame (or (seq-find #'display-graphic-p (frame-list))
                       (selected-frame)))
            (img (apply #'create-image file nil nil props)))
        (when img (image-size img t frame))
        img)
    (error nil)))

(defun reddigg-ui--animate (img pos)
  "Animate IMG from its first frame, if it has frames, shown at POS.
POS makes the animation stop by itself once it is no longer the image
at that position.  GIFs are worth this in a post or the viewer, not in
a listing of forty thumbnails."
  (when (and (consp img) (image-multi-frame-p img))
    (image-animate img nil t pos))
  img)

(defun reddigg-ui--stop-animation (img)
  "Stop IMG's animation."
  (when (consp img)
    (when-let* ((timer (image-animate-timer img)))
      (cancel-timer timer))))

;; Fetches are queued: a listing asks for forty thumbnails at once, and
;; forty simultaneous TLS handshakes, filters and image decodes inside
;; one redisplay-sensitive daemon is what this file must not do.  At most
;; `reddigg-ui-max-fetches' run; the rest wait their turn.  Every slot is
;; freed by a timer too, so a stalled connection cannot hold one forever.

(defcustom reddigg-ui-max-fetches 4
  "Image downloads in flight at the same time."
  :type 'integer)

(defvar reddigg-ui--fetch-queue nil "Pending download thunks, oldest last.")
(defvar reddigg-ui--fetch-active 0 "Downloads in flight.")

(defun reddigg-ui--fetch-pump ()
  "Start queued downloads while there is a free slot."
  (while (and reddigg-ui--fetch-queue
              (< reddigg-ui--fetch-active reddigg-ui-max-fetches))
    (let ((job (car (last reddigg-ui--fetch-queue))))
      (setq reddigg-ui--fetch-queue (butlast reddigg-ui--fetch-queue))
      (cl-incf reddigg-ui--fetch-active)
      (condition-case nil (funcall job)
        (error (setq reddigg-ui--fetch-active
                     (max 0 (1- reddigg-ui--fetch-active))))))))

(defun reddigg-ui--download (url file done)
  "Download URL into FILE, then call DONE with non-nil on success.
Runs inside a queue slot; DONE is called exactly once, outside any
process filter, and may not signal."
  (let* ((finished nil) timer buf
         (finish (lambda (ok)
                   (unless finished
                     (setq finished t)
                     (when timer (cancel-timer timer))
                     (when (buffer-live-p buf)
                       (let ((p (get-buffer-process buf)))
                         (when p (delete-process p)))
                       (kill-buffer buf))
                     (setq reddigg-ui--fetch-active
                           (max 0 (1- reddigg-ui--fetch-active)))
                     ;; Leave the filter before doing anything else.
                     (run-at-time 0 nil
                                  (lambda ()
                                    (condition-case nil (funcall done ok) (error nil))
                                    (reddigg-ui--fetch-pump)))))))
    (setq timer (run-at-time 25 nil (lambda () (funcall finish nil))))
    (setq buf
          (condition-case nil
              (url-retrieve
               url
               (lambda (status)
                 (let ((ok nil) (data nil))
                   (condition-case nil
                       (progn
                         (unless (plist-get status :error)
                           (goto-char (point-min))
                           (when (re-search-forward "\r?\n\r?\n" nil t)
                             (setq data (buffer-substring-no-properties
                                         (point) (point-max)))))
                         (when (and data (> (length data) 100))
                           (make-directory (file-name-directory file) t)
                           (let ((coding-system-for-write 'binary))
                             (write-region data nil file nil 'quiet))
                           (setq ok t)))
                     (error nil))
                   (funcall finish ok)))
               nil t t)
            (error nil)))
    (unless buf (funcall finish nil))))

(defvar reddigg-ui--inflight (make-hash-table :test 'equal)
  "URL -> t while its download is queued or running.")

(defvar reddigg-ui--waiters (make-hash-table :test 'equal)
  "URL -> thunks to run with the download's success, oldest last.")

(defun reddigg-ui--ensure-file (url then &optional jump)
  "Make URL's bytes exist on disk, then call THEN with success.
One download per URL: a caller arriving while it runs waits for the same
bytes instead of starting a second request.  JUMP puts this download at
the head of the queue, for the picture someone is looking at right now
instead of the forty thumbnails a listing already asked for."
  (let ((file (reddigg-ui--image-file url)))
    (cond
     ((file-readable-p file) (funcall then t))
     ((gethash url reddigg-ui--inflight)
      (push then (gethash url reddigg-ui--waiters)))
     (t
      (puthash url t reddigg-ui--inflight)
      (push then (gethash url reddigg-ui--waiters))
      ;; The queue runs oldest first (`--fetch-pump' takes from its
      ;; tail), so appending here is what jumping it means.
      (let ((job (lambda ()
                   (reddigg-ui--download
                    url file
                    (lambda (ok)
                      (remhash url reddigg-ui--inflight)
                      (let ((waiters (nreverse (gethash url reddigg-ui--waiters))))
                        (remhash url reddigg-ui--waiters)
                        (dolist (w waiters)
                          (condition-case nil (funcall w ok) (error nil)))))))))
        (if jump
            (setq reddigg-ui--fetch-queue (append reddigg-ui--fetch-queue (list job)))
          (push job reddigg-ui--fetch-queue)))
      (reddigg-ui--fetch-pump)))))

(defun reddigg-ui--fetch-image (url cb &rest props)
  "Get URL's image made with PROPS and call CB with it, or with nil.
Images already on disk are not fetched again.  CB never runs inside a
process filter and a signal in it is swallowed."
  (reddigg-ui--load-image url cb t props))

(defun reddigg-ui--load-image (url cb cache props &optional jump)
  "Fetch URL, decode it with PROPS, call CB with the image.
CACHE decides whether the decoded image goes into
`reddigg-ui--image-mem' (an original is ten times a preview and the
viewer wants one of them alive, so those are decoded again from the
disk cache instead); PROPS are the `create-image' keywords the call
needs (nil for the picture's own pixels).  JUMP skips ahead in the
download queue."
  (let* ((key (cons url props))
         (file (reddigg-ui--image-file url))
         (deliver (lambda (img)
                    (condition-case err (funcall cb img)
                      (error (message "reddigg: image callback: %s"
                                      (error-message-string err))))))
         (keep (lambda (img)
                 (when (and cache img) (puthash key img reddigg-ui--image-mem))
                 img)))
    (cond
     ((and cache (gethash key reddigg-ui--image-mem))
      (funcall deliver (gethash key reddigg-ui--image-mem)))
     ((file-readable-p file)
      (funcall deliver (funcall keep (apply #'reddigg-ui--make-image
                                             file props))))
     (t
      (reddigg-ui--ensure-file
       url
       (lambda (ok)
         (funcall deliver (funcall keep (and ok (apply #'reddigg-ui--make-image
                                                        file props)))))
       jump)))))

(defun reddigg-ui--prefetch (url)
  "Download URL's bytes for later, without decoding them.
Cheap and idempotent: nothing happens for an image already on disk or
one that is already downloading, so callers may ask freely."
  (when (and (stringp url)
             (not (file-readable-p (reddigg-ui--image-file url))))
    (reddigg-ui--ensure-file url #'ignore)))

;; Show it.  The cell is one character whose display is a placeholder
;; space of the cell's size until the image arrives; the image then takes
;; its place and the gap after it is re-measured so the text column stays
;; where it was, whatever aspect ratio reddit served.

(defun reddigg-ui--insert-cell (width height gap)
  "Insert a thumbnail cell WIDTHxHEIGHT with GAP pixels after it.
Return a plist (:beg :gap :id) of markers and this cell's identity."
  (let* ((id (gensym "reddigg-cell"))
         (beg (point-marker)))
    (insert (propertize " "
                        'display (list 'space :width (list width)
                                       :height (list height))
                        'face 'reddigg-ui-thumb
                        'reddigg-ui-cell id))
    (let ((gap-marker (point-marker)))
      (insert (reddigg-ui--px gap))
      (list :beg beg :gap gap-marker :id id))))

(defun reddigg-ui--image-width-px (img buffer)
  "Pixel width of IMG, measured on BUFFER's frame; 0 when it cannot be."
  (condition-case nil
      (car (image-size img t (let ((w (get-buffer-window buffer t)))
                               (if w (window-frame w) (selected-frame)))))
    (error 0)))

(defun reddigg-ui--show-image-in-cell (cell url column animate &rest props)
  "Put URL's image in CELL, the cell plus gap ending at COLUMN pixels.
When ANIMATE, a gif starts playing there.  Does nothing when the row
was redrawn meanwhile (the cell is found by its own identity, not by
position)."
  (apply #'reddigg-ui--fetch-image
   url
   (lambda (img)
     (when (and img (marker-buffer (plist-get cell :beg)))
       (with-current-buffer (marker-buffer (plist-get cell :beg))
         (let* ((beg (plist-get cell :beg))
                (gap (plist-get cell :gap))
                (inhibit-read-only t))
           (when (and (< beg (point-max))
                      (eq (get-text-property beg 'reddigg-ui-cell)
                          (plist-get cell :id)))
             ;; The image takes the placeholder's place, and the gap shrinks
             ;; or grows so the text keeps its column.
             (put-text-property beg (1+ beg) 'display img)
             (when animate
               (reddigg-ui--animate img (marker-position beg)))
             (when (and gap (< gap (point-max)))
               (put-text-property
                gap (1+ gap) 'display
                (list 'space :width
                      (list (max 1 (- column (reddigg-ui--image-width-px
                                              img (marker-buffer beg)))))))))))))
   props))

(defun reddigg-ui--insert-thumb (url)
  "Insert the row thumbnail cell for URL (nil: an empty cell)."
  (let ((cell (reddigg-ui--insert-cell reddigg-ui-thumb-width
                                       reddigg-ui-thumb-height
                                       reddigg-ui-thumb-gap)))
    (when url
      (reddigg-ui--show-image-in-cell cell url (reddigg-ui--text-column) nil
                                      :max-width reddigg-ui-thumb-width
                                      :max-height reddigg-ui-thumb-height))
    cell))

(defun reddigg-ui--gallery-urls (post)
  "Gallery image URLs of POST, using a preview resolution when there is one.
`reddigg--gallery-urls' builds the full-size i.redd.it link; reddit's
preview of the same id is a fraction of the bytes and still wider than
any window, and an animated item still gets its gif."
  (let ((meta (gethash "media_metadata" post))
        (gallery (gethash "gallery_data" post)))
    (if (not (and (hash-table-p meta) (hash-table-p gallery)))
        (reddigg--gallery-urls post)
      (delq nil
            (mapcar
             (lambda (item)
               (let* ((id (gethash "media_id" item))
                      (info (and id (gethash id meta)))
                      (res (and (hash-table-p info)
                                (reddigg-ui--list (gethash "p" info))))
                      (pick (or (car (last (seq-filter
                                            (lambda (r)
                                              (<= (or (gethash "x" r) 0)
                                                  reddigg-ui-image-width))
                                            res)))
                                (car (last res)))))
                 (or (and (equal (gethash "e" info) "AnimatedImage")
                          (reddigg-ui--get-in info "s" "gif"))
                     (and pick (gethash "u" pick))
                     (reddigg-ui--get-in info "s" "u")
                     (and pick (gethash "u" pick)))))
             (reddigg-ui--list (gethash "items" gallery)))))))

(defun reddigg-ui--thumb-spec (post)
  "Return (URL WIDTH HEIGHT) for POST's row thumbnail, or nil."
  (when post
    (let* ((img (reddigg-ui--get-in post "preview" "images" 0))
           (res (and img (reddigg-ui--list (gethash "resolutions" img))))
           (pick (or (seq-find (lambda (r) (>= (or (gethash "width" r) 0)
                                               reddigg-ui-thumb-width))
                               res)
                     (car (last res)))))
      (cond
       (pick (list (gethash "url" pick) (gethash "width" pick) (gethash "height" pick)))
       ((eq (gethash "is_gallery" post) t)
        (when-let* ((url (car (reddigg-ui--gallery-urls post))))
          (list url reddigg-ui-thumb-width reddigg-ui-thumb-height)))))))

;;;; text formatting

(defun reddigg-ui--format-body (text)
  "TEXT with quote, code and heading lines highlighted in place."
  (let ((in-fence nil) out)
    (dolist (line (split-string (or text "") "\n"))
      (push
       (cond
        ((string-match-p "\\`\\s-*```" line)
         (setq in-fence (not in-fence))
         (propertize line 'face 'reddigg-ui-code))
        (in-fence (propertize line 'face 'reddigg-ui-code))
        ((string-match-p "\\`\\(?: \\{4,\\}\\|\t\\)" line)
         (propertize line 'face 'reddigg-ui-code))
        ((string-match-p "\\`&?>" line) (propertize line 'face 'reddigg-ui-quote))
        ((string-match-p "\\`#+ " line) (propertize line 'face 'reddigg-ui-heading))
        (t (let ((s (copy-sequence line)) (i 0))
             (while (string-match "`[^`\n]+`" s i)
               (add-face-text-property (match-beginning 0) (match-end 0)
                                       'reddigg-ui-code nil s)
               (setq i (match-end 0)))
             s)))
       out))
    (string-join (nreverse out) "\n")))

;;;; post page state

(defvar-local reddigg-ui--post nil "The post hash table of this page.")
(defvar-local reddigg-ui--from nil "The listing buffer this post came from.")
(defvar-local reddigg-ui--index nil "Position of the post in its listing.")
(defvar-local reddigg-ui--restore nil "Window configuration to put back on DEL.")
(put 'reddigg-ui--restore 'permanent-local t)
(defvar-local reddigg-ui--new-ids nil "Ids collected while rendering, marked seen at the end.")
(defvar-local reddigg-ui--path nil "Reddit permalink this post page shows.")
(defvar-local reddigg-ui--prior nil "Non-nil when the post was seen before this visit.")
(defvar-local reddigg-ui--gal-urls nil "Images of the post on this page.")
(defvar-local reddigg-ui--gal-index 0 "Which of them is shown.")
(defvar-local reddigg-ui--gal-cell nil "The cell showing it.")
(defvar-local reddigg-ui--gal-counter nil "Marker at the counter line's text.")


;;;; modes and keys
;;
;; n/p step rows (elfeed's letters); t/c stay xah-fly's next/previous
;; line, so text still moves the way it does everywhere else.  The maps
;; below are the pages' own; xah's motion letters are put over them by
;; `reddigg-ui--apply-motion-keys' ("xah-fly-keys' motion letters").

;; The maps are `defvar'd empty and filled by the `define-key' calls
;; below: a reload then rebinds keys in the existing map objects.  (A
;; `let'-built map in a `defvar' would keep its first contents forever,
;; since `defvar' does not re-evaluate a bound variable, while the modes'
;; child maps hold on to the parent they were given the first time.)

(defvar reddigg-ui-mode-map (make-sparse-keymap)
  "Keys shared by the reddigg pages.")

(define-key reddigg-ui-mode-map "n" #'reddigg-ui-next)
(define-key reddigg-ui-mode-map "p" #'reddigg-ui-prev)
(define-key reddigg-ui-mode-map "q" #'reddigg-ui-quit)
(define-key reddigg-ui-mode-map "l" #'reddigg-ui-back)
(define-key reddigg-ui-mode-map (kbd "DEL") #'reddigg-ui-back)
(define-key reddigg-ui-mode-map (kbd "<delete>") #'reddigg-ui-back)
(define-key reddigg-ui-mode-map "g" #'reddigg-ui-reload)
(define-key reddigg-ui-mode-map "h" #'reddigg-ui-home)
(define-key reddigg-ui-mode-map "v" #'reddigg-ui-play)
(define-key reddigg-ui-mode-map "o" #'reddigg-ui-browse)
(define-key reddigg-ui-mode-map "w" #'reddigg-ui-copy-link)
(define-key reddigg-ui-mode-map "W" #'reddigg-ui-copy-media-link)
(define-key reddigg-ui-mode-map "s" #'reddigg-ui-save-image)
(define-key reddigg-ui-mode-map "V" #'reddigg-ui-save-video)
(define-key reddigg-ui-mode-map "u" #'reddigg-ui-user-at-point)
(define-key reddigg-ui-mode-map "U" #'reddigg-ui-user)
(define-key reddigg-ui-mode-map "i" #'reddigg-ui-peek-image)
(define-key reddigg-ui-mode-map "I" #'reddigg-ui-view-image)
(define-key reddigg-ui-mode-map (kbd "<mouse-1>") #'reddigg-ui--mouse-open)
(define-key reddigg-ui-mode-map "?" #'describe-mode)

(defun reddigg-ui--hint (label &optional command)
  "LABEL for the header line, clickable when COMMAND is given."
  (let ((s (propertize label 'face 'reddigg-ui-header-dim 'mouse-face 'highlight)))
    (if (not command) s
      (let ((m (make-sparse-keymap)))
        (define-key m [header-line mouse-1] command)
        (add-text-properties 0 (length s) (list 'local-map m) s)
        s))))

(defun reddigg-ui--hints (&rest pairs)
  "Join LABEL, COMMAND pairs into one header line string."
  (mapconcat (lambda (p) (reddigg-ui--hint (car p) (cdr p))) pairs " · "))

(defun reddigg-ui--key (command fallback)
  "Key that runs COMMAND in this page, as a string, or FALLBACK.
Read off the local map, so a key `reddigg-ui-motion-keys' pushed off
its letter shows where it went."
  (or (ignore-errors
        (when-let* ((keys (where-is-internal command (list (current-local-map)) t)))
          (key-description keys)))
      fallback))

(defun reddigg-ui--save-label ()
  "Header line label for saving a picture, with the key it has in this page."
  (concat (reddigg-ui--key #'reddigg-ui-save-image "s") " save"))

(defun reddigg-ui--header (left &optional right)
  "Header line text: LEFT, then RIGHT pinned to the right edge."
  (concat " " (propertize left 'face 'reddigg-ui-header)
          (when right
            (concat (propertize " " 'display '(space :align-to (- right 2)))
                    (if (text-property-not-all 0 (length right) 'face nil right)
                        right
                      (propertize right 'face 'reddigg-ui-header-dim))))))

(define-derived-mode reddigg-ui-mode special-mode "reddigg"
  "Base mode of the reddigg pages.
The header line shows the keys of this page, each read off its map:
xah-fly-keys' motion letters always move, and what a page had on one
of them sits on its capital, else M-letter (`reddigg-ui-motion-keys')."
  (setq-local truncate-lines nil
              buffer-undo-list t
              revert-buffer-function (lambda (&rest _) (reddigg-ui-reload)))
  (add-hook 'after-change-major-mode-hook #'reddigg-ui--apply-motion-keys nil t)
  (visual-line-mode 1))

(define-derived-mode reddigg-ui-home-mode reddigg-ui-mode "reddigg-home"
  "Account subscriptions.")
(define-derived-mode reddigg-ui-list-mode reddigg-ui-mode "reddigg-list"
  "A sub's posts."
  (add-hook 'post-command-hook #'reddigg-ui--peek-follow-command nil t))
(define-derived-mode reddigg-ui-user-mode reddigg-ui-list-mode "reddigg-user"
  "A user's submitted posts or their comments.")
(define-derived-mode reddigg-ui-post-mode reddigg-ui-mode "reddigg-post"
  "A post with its comments."
  (goto-address-mode 1))

(define-key reddigg-ui-home-mode-map (kbd "RET") #'reddigg-ui-home-open)
(define-key reddigg-ui-home-mode-map "o" #'reddigg-ui-goto-sub)
(define-key reddigg-ui-list-mode-map (kbd "RET") #'reddigg-ui-list-open)
(define-key reddigg-ui-list-mode-map "S" #'reddigg-ui-sort)
(define-key reddigg-ui-list-mode-map "T" #'reddigg-ui-scope)
(define-key reddigg-ui-list-mode-map ">" #'reddigg-ui-more-posts)
(define-key reddigg-ui-list-mode-map "H" #'reddigg-ui-toggle-hide-seen)
(define-key reddigg-ui-list-mode-map "o" #'reddigg-ui-browse)
(define-key reddigg-ui-user-mode-map (kbd "RET") #'reddigg-ui-user-ret)
(define-key reddigg-ui-user-mode-map "t" #'reddigg-ui-user-tab)
(define-key reddigg-ui-user-mode-map "O" #'reddigg-ui-user-browse)
(define-key reddigg-ui-post-mode-map (kbd "RET") #'reddigg-ui-post-ret)
(define-key reddigg-ui-post-mode-map (kbd "TAB") #'reddigg-ui-fold)
(define-key reddigg-ui-post-mode-map (kbd "<tab>") #'reddigg-ui-fold)
(define-key reddigg-ui-post-mode-map (kbd "<backtab>") #'reddigg-ui-fold-all)
(define-key reddigg-ui-post-mode-map "[" #'reddigg-ui-gallery-prev)
(define-key reddigg-ui-post-mode-map "]" #'reddigg-ui-gallery-next)
(define-key reddigg-ui-post-mode-map (kbd "<mouse-1>") #'reddigg-ui--mouse-open)

;;;; xah-fly-keys' motion letters
;;
;; A modal editor's motion letters were motions only where a page did
;; not bind the letter itself: s saved a picture, h went home, g
;; reloaded, and the same letter moved on one page and did something
;; else on the next.  `reddigg-ui-motion-keys', set in the config from
;; xah's command map (the ruffle `grout-motion-keys' plays for grout
;; pages), makes those letters always move, and what a page had on them
;; moves to their capital, else M-letter: save leaves s for M-s where S
;; sorts (it keeps S in a post, where nothing else wants it), home
;; leaves h for M-h (H hides seen), reload leaves g for G, a user
;; page's t for M-t (T is scope).  The viewer keeps no exception: its
;; panning H/N/C/T, the gif G, save S.
;;
;; n and p stay the pages' own (`reddigg-ui-own-motion-keys'): the rows
;; step on them, a row having no columns to move through, and xah's p
;; is `kill-word', not a motion.  nil `reddigg-ui-motion-keys' (an
;; Emacs without xah-fly-keys) leaves every page its own keys.

(defcustom reddigg-ui-motion-keys nil
  "Keys that always move in the reddigg pages, over the page's own binding.
An alist of (KEY . COMMAND), KEY as for `kbd', or a function of no
argument returning one, called as each page starts; nil leaves every
page its own keys.  What a page bound on such a key moves to its
capital, else to M-KEY, and the header line shows where."
  :type '(choice (const :tag "Off" nil)
                 (alist :key-type string :value-type function)
                 function)
  :group 'reddigg-ui)

(defvar reddigg-ui-own-motion-keys '((reddigg-ui-mode . ("n" "p"))
                                     (reddigg-ui-peek-mode . ("n" "p")))
  "Alist (MAJOR-MODE . KEYS): motion keys a page keeps for itself.
The listings step rows on n/p, a row having no columns to move
through, and the pane steps its pictures; elsewhere they are motions
like the rest, and what the page had on them moves.")

(defun reddigg-ui--motion-keys ()
  "The page's `reddigg-ui-motion-keys', less the keys it keeps itself."
  (let ((keys (if (functionp reddigg-ui-motion-keys)
                  (funcall reddigg-ui-motion-keys)
                reddigg-ui-motion-keys)))
    (seq-remove (lambda (pair)
                  (seq-some (lambda (entry)
                              (and (derived-mode-p (car entry))
                                   (member (car pair) (cdr entry))))
                            reddigg-ui-own-motion-keys))
                keys)))

(defun reddigg-ui--displaced-key (key map)
  "Key in MAP to give KEY's command instead: its capital, else M-KEY."
  (let ((capital (upcase key)))
    (seq-find (lambda (candidate) (null (lookup-key map (kbd candidate))))
              (delq nil (list (and (not (equal capital key)) capital)
                              (concat "M-" key))))))

(defun reddigg-ui--other-key-p (command map keys)
  "Non-nil if COMMAND has a key in MAP other than the ones in KEYS.
KEYS are vectors; mouse events don't count."
  (seq-some (lambda (key)
              (not (or (member key keys)
                       (string-match-p "mouse\\|wheel" (key-description key)))))
            (where-is-internal command (list map))))

(defun reddigg-ui--motion-keymap (base motion-keys)
  "Keymap over BASE giving MOTION-KEYS, (KEY . COMMAND), to motion.
What BASE had on those keys moves as `reddigg-ui--displaced-key' says."
  (let ((map (make-sparse-keymap))
        (keys (mapcar (lambda (pair) (kbd (car pair))) motion-keys)))
    (set-keymap-parent map base)
    (dolist (pair motion-keys)
      (define-key map (kbd (car pair)) (cdr pair)))
    (dolist (pair motion-keys)
      (let ((key (kbd (car pair)))
            (old (lookup-key base (kbd (car pair)))))
        (when (and (symbolp old) (commandp old)
                   (not (eq old (cdr pair)))
                   (not (rassq old motion-keys))
                   ;; special-mode's own (q `quit-window'), not the page's.
                   (not (eq old (lookup-key special-mode-map key)))
                   (not (reddigg-ui--other-key-p old map keys)))
          (when-let* ((free (reddigg-ui--displaced-key (car pair) map)))
            (define-key map (kbd free) old)))))
    map))

(defvar-local reddigg-ui--motion-base nil
  "The page's own map, under `reddigg-ui--motion-keymap's.")

(defun reddigg-ui--page-mode-p ()
  "Non-nil if the current buffer is one of the reddigg pages."
  (derived-mode-p 'reddigg-ui-mode 'reddigg-ui-image-mode 'reddigg-ui-peek-mode))

(defun reddigg-ui--apply-motion-keys ()
  "Put `reddigg-ui-motion-keys' over the page's map.
Again in the same page, over its own map still, not the last result."
  (when (and (reddigg-ui--page-mode-p) reddigg-ui-motion-keys)
    (let* ((base (or reddigg-ui--motion-base (current-local-map)))
           (motion (reddigg-ui--motion-keys)))
      (setq reddigg-ui--motion-base base)
      (use-local-map (reddigg-ui--motion-keymap base motion)))))

;;;; mouse
;;
;; One handler for every page: what the click landed on decides.  It
;; runs in the clicked window, so a listing with the peek open stays
;; where it is and nothing about focus changes beyond the click itself.

(defun reddigg-ui--mouse-open (event)
  "Open whatever was clicked in EVENT."
  (interactive "e")
  (let* ((pos (event-start event))
         (win (posn-window pos))
         (pt (posn-point pos)))
    (unless (windowp win) (user-error "Nothing here"))
    (with-selected-window win
      (with-current-buffer (window-buffer win)
        (when (integer-or-marker-p pt) (goto-char pt))
        (cond
         ((derived-mode-p 'reddigg-ui-peek-mode) (reddigg-ui-peek-view))
         ((derived-mode-p 'reddigg-ui-image-mode) nil)
         ((and (derived-mode-p 'reddigg-ui-post-mode) (reddigg-ui--image-at-point-p))
          (reddigg-ui-view-image))
         ((reddigg-ui--prop 'reddigg-ui-more) (reddigg-ui--load-more))
         ((reddigg-ui--prop 'reddigg-ui-post) (reddigg-ui-list-open))
         ((reddigg-ui--prop 'reddigg-ui-sub) (reddigg-ui-home-open))
         ((reddigg-ui--prop 'reddigg-ui-more-posts) (reddigg-ui-more-posts))
         ((thing-at-point 'url t)
          (let ((url (thing-at-point 'url t)))
            (if (reddigg-ui--image-url-p url)
                ;; No post behind a link in a listing's row: it is walked
                ;; on its own.
                (reddigg-ui--view-image (reddigg-ui--current-post) url)
              (browse-url url))))
         (t nil))))))

;;;; navigation

(defun reddigg-ui--item-start ()
  "Start of the nav item containing point (or the one above it)."
  (let ((p (point)))
    (while (and (> p (point-min)) (not (get-text-property p 'reddigg-ui-item-start)))
      (setq p (1- p)))
    p))

(defun reddigg-ui--next-start (from)
  "Start of the first item after FROM, or nil."
  (let ((p from))
    (while (and (setq p (next-single-property-change p 'reddigg-ui-item-start))
                (not (get-text-property p 'reddigg-ui-item-start))))
    p))

(defun reddigg-ui--row-next ()
  "Move to the next row of this page."
  (let ((p (reddigg-ui--next-start (point))))
    (if p (goto-char p) (message "last one"))))

(defun reddigg-ui--row-prev ()
  "Move to the previous row of this page."
  (let ((p (1- (reddigg-ui--item-start))))
    (while (and (> p (point-min)) (not (get-text-property p 'reddigg-ui-item-start)))
      (setq p (1- p)))
    (if (get-text-property p 'reddigg-ui-item-start)
        (goto-char p)
      (message "first one"))))

(defun reddigg-ui-next ()
  "Next row, next post in a post page, next image while peeking."
  (interactive)
  (cond ((derived-mode-p 'reddigg-ui-post-mode) (reddigg-ui-walk-next))
        ((reddigg-ui--peek-window) (reddigg-ui--peek-step 1))
        (t (reddigg-ui--row-next))))

(defun reddigg-ui-prev ()
  "Previous row, previous post in a post page, previous image while peeking."
  (interactive)
  (cond ((derived-mode-p 'reddigg-ui-post-mode) (reddigg-ui-walk-prev))
        ((reddigg-ui--peek-window) (reddigg-ui--peek-step -1))
        (t (reddigg-ui--row-prev))))

(defun reddigg-ui--mark-item (beg end &rest props)
  "Make BEG..END a nav item carrying PROPS."
  (add-text-properties beg end (append '(reddigg-ui-nav t) props))
  (put-text-property beg (1+ beg) 'reddigg-ui-item-start t))

(defun reddigg-ui--prop (prop)
  "PROP at point, or at the start of the item containing point."
  (or (get-text-property (point) prop)
      (get-text-property (reddigg-ui--item-start) prop)))

(defun reddigg-ui-back ()
  "Close the peek pane, leave the post for its listing, or bury the page."
  (interactive)
  (cond
   ((reddigg-ui--peek-window) (reddigg-ui-peek-close))
   ((and (derived-mode-p 'reddigg-ui-post-mode) reddigg-ui--restore)
    (let ((config reddigg-ui--restore))
      (setq reddigg-ui--restore nil)
      (set-window-configuration config)
      (set-buffer (window-buffer (selected-window)))))
   (t (quit-window t))))

;;;; quitting
;;
;; q leaves reddigg altogether: every page buffer, the pane and the
;; viewer go, and the frame is put back the way it was before reddigg
;; was entered.  DEL is the one-level back (`reddigg-ui-back', close
;; the pane, back from the viewer to the post): browsing reddit means
;; going in and out often, and going out should not mean walking back
;; up the levels first.

(defvar reddigg-ui--entry-config nil
  "Frame as it was before reddigg was entered.
`reddigg-ui-quit' puts it back; nil while reddigg is not on screen.")

(defun reddigg-ui--page-buffers ()
  "Every live reddigg buffer: the pages, the pane and the viewer."
  (seq-filter (lambda (buf)
                (with-current-buffer buf
                  (derived-mode-p 'reddigg-ui-mode 'reddigg-ui-image-mode
                                  'reddigg-ui-peek-mode)))
              (buffer-list)))

(defun reddigg-ui--note-entry ()
  "Remember the frame, unless reddigg is already on screen.
Called by the entry commands, so going home or opening a sub inside
reddigg keeps the frame from before the whole visit."
  (unless (reddigg-ui--page-buffers)
    (setq reddigg-ui--entry-config (current-window-configuration))))

(defun reddigg-ui-quit ()
  "Leave reddigg: kill its buffers and put the frame back as it was."
  (interactive)
  (let ((config reddigg-ui--entry-config)
        (buffers (reddigg-ui--page-buffers)))
    (setq reddigg-ui--entry-config nil)
    (unless (and config (ignore-errors (set-window-configuration config) t))
      ;; No frame to go back to (reddigg was opened in a frame of its
      ;; own, or the windows changed under us): drop the pane's side
      ;; window and leave this one on a buffer reddigg did not make.
      (reddigg-ui-peek-close)
      (switch-to-buffer
       (or (seq-find (lambda (buf)
                       (and (not (memq buf buffers))
                            (not (string-prefix-p " " (buffer-name buf)))))
                     (buffer-list))
           (get-buffer-create "*scratch*"))))
    (dolist (buf buffers)
      (when (buffer-live-p buf) (kill-buffer buf)))))

;;;; home

(defvar reddigg-ui--home-buffer "*reddigg*")

(defun reddigg-ui--read-cache ()
  "(TIME . SUBS) from the cache file, or nil."
  (let ((f (expand-file-name reddigg-ui-cache-file)))
    (when (file-readable-p f)
      (ignore-errors
        (with-temp-buffer (insert-file-contents f) (read (current-buffer)))))))

(defun reddigg-ui--write-cache (subs)
  (let ((f (expand-file-name reddigg-ui-cache-file)))
    (make-directory (file-name-directory f) t)
    (with-temp-file f (prin1 (cons (float-time) subs) (current-buffer)))))

(defun reddigg-ui--fetch-subs (cb &optional after acc)
  "Page through the account's subscriptions.
Call CB with a list of (NAME SUBSCRIBERS ICON-URL)."
  (reddigg-ui--get
   (concat "/subreddits/mine/subscriber.json?limit=100&raw_json=1"
           (and after (concat "&after=" after)))
   (lambda (res)
     (let* ((data (gethash "data" res))
            (acc (append acc
                         (mapcar (lambda (c)
                                   (let ((d (gethash "data" c)))
                                     (list (gethash "display_name" d)
                                           (gethash "subscribers" d)
                                           (let ((icon (or (gethash "community_icon" d)
                                                           (gethash "icon_img" d))))
                                             (and (stringp icon) (not (string-empty-p icon))
                                                  icon)))))
                                 (reddigg-ui--list (gethash "children" data)))))
            (next (gethash "after" data)))
       (if (and next (< (length acc) 1000))
           (reddigg-ui--fetch-subs cb next acc)
         (funcall cb (sort acc (lambda (a b)
                                 (string< (downcase (car a)) (downcase (car b)))))))))))

(defun reddigg-ui--insert-home-row (name label extra icon)
  "Insert a home row for sub NAME, its LABEL, EXTRA note and ICON url."
  (let ((b (point))
        (cell nil))
    (if icon
        (setq cell (reddigg-ui--insert-cell reddigg-ui-icon-size
                                            reddigg-ui-icon-size 8))
      (insert (propertize " " 'display (list 'space :width (list reddigg-ui-icon-size)
                                             :height (list reddigg-ui-icon-size))
                          'face 'reddigg-ui-icon)
              (reddigg-ui--px 8)))
    (insert (propertize (format "%-26s" label) 'face 'reddigg-ui-sub)
            (propertize (or extra "") 'face 'reddigg-ui-meta)
            "\n")
    (reddigg-ui--mark-item b (point) 'reddigg-ui-sub name)
    (when (and icon cell)
      (reddigg-ui--show-image-in-cell
       cell icon (+ reddigg-ui-icon-size 8) nil
       :max-width reddigg-ui-icon-size :max-height reddigg-ui-icon-size))))

(defun reddigg-ui--render-home (subs)
  (with-current-buffer (get-buffer-create reddigg-ui--home-buffer)
    (let ((inhibit-read-only t)
          (line (line-number-at-pos))
          (name (get-text-property (point) 'reddigg-ui-sub)))
      (erase-buffer)
      (setq header-line-format
            (reddigg-ui--header (format "reddit · %d subs" (length subs))
                                (reddigg-ui--hints (cons "RET open" #'reddigg-ui-home-open)
                                                   (cons "o sub" #'reddigg-ui-goto-sub)
                                                   (cons (concat (reddigg-ui--key #'reddigg-ui-reload "g")
                                                                 " refresh")
                                                         (lambda () (interactive) (reddigg-ui-home t))))))
      (dolist (p reddigg-ui-pinned)
        (reddigg-ui--insert-home-row p (concat "r/" p) "  pinned" nil))
      (reddigg-ui--insert-home-row :front "Frontpage" "  your home feed" nil)
      (insert "\n" (propertize (format "SUBBED %d" (length subs))
                               'face 'reddigg-ui-header-dim) "\n\n")
      (dolist (s subs)
        (reddigg-ui--insert-home-row
         (nth 0 s) (concat "r/" (nth 0 s))
         (if (nth 1 s)
             (format "  %s members" (reddigg-ui--num (nth 1 s)))
           "")
         (nth 2 s)))
      (goto-char (point-min))
      (if-let* ((m (and name (text-property-search-forward 'reddigg-ui-sub name #'equal))))
          (goto-char (prop-match-beginning m))
        (goto-char (point-min))
        (forward-line (max 0 (1- line))))
      (reddigg-ui--snap))))

(defun reddigg-ui--snap ()
  "Move point to the nearest item at or after it."
  (unless (get-text-property (point) 'reddigg-ui-nav)
    (let ((p (reddigg-ui--next-start (point))))
      (when p (goto-char p)))))

;;;###autoload
(defun reddigg-ui-home (&optional force)
  "Open the home page.  With FORCE (prefix), refetch the subscriptions."
  (interactive "P")
  (reddigg-ui--note-entry)
  (let ((buf (get-buffer-create reddigg-ui--home-buffer)))
    (with-current-buffer buf
      (unless (derived-mode-p 'reddigg-ui-home-mode) (reddigg-ui-home-mode)))
    (switch-to-buffer buf)
    (let ((cache (reddigg-ui--read-cache)))
      (when cache (reddigg-ui--render-home (cdr cache)))
      (when (or force (not cache)
                (> (- (float-time) (car cache)) reddigg-ui-cache-ttl))
        (message "reddigg: loading subscriptions...")
        (reddigg-ui--fetch-subs
         (lambda (subs)
           (reddigg-ui--write-cache subs)
           (when (buffer-live-p buf) (reddigg-ui--render-home subs))
           (message "reddigg: %d subscriptions" (length subs))))
        (unless cache (reddigg-ui--render-home nil))))))

(defun reddigg-ui-home-open ()
  "Open the sub at point."
  (interactive)
  (let ((s (get-text-property (point) 'reddigg-ui-sub)))
    (if s (reddigg-ui-sub s) (user-error "No sub here"))))

(defun reddigg-ui-goto-sub (sub)
  "Open SUB by name."
  (interactive (list (completing-read
                      "Sub: " (mapcar #'car (cdr (reddigg-ui--read-cache))))))
  (reddigg-ui-sub (string-remove-prefix "r/" sub)))

;;;; listing

(defvar-local reddigg-ui--sub nil "Sub name, or :front.")
(defvar-local reddigg-ui--user nil
  "User whose page this listing is, or nil for a sub's listing.")
(defvar-local reddigg-ui--tab 'submitted
  "Tab of a user page: `submitted' or `comments'.")
(defvar-local reddigg-ui--sort 'hot)
(defvar-local reddigg-ui--scope 'week)
(defvar-local reddigg-ui--after nil)
(defvar-local reddigg-ui--posts nil "Post hash tables loaded so far.")
(defvar-local reddigg-ui--hide-seen nil)
(defvar-local reddigg-ui--loading nil "A page of posts is in flight.")


(defun reddigg-ui--list-path (sub sort scope after)
  "Reddit path for the listing of SUB (or of `reddigg-ui--user'), SORT and
SCOPE, after AFTER."
  (if reddigg-ui--user
      (reddigg-ui--user-path reddigg-ui--user reddigg-ui--tab sort scope after)
    ;; old.reddit is picky through the bridge: top and controversial work
    ;; as a path segment (`/r/x/top.json'; a `sort=top' query is ignored
    ;; and gives hot), while hot, new and rising as segments answer 403
    ;; and want the bare listing, new/rising with `sort=' in the query.
    (concat (if (eq sub :front) "" (format "/r/%s" sub))
            (if (memq sort '(top controversial)) (format "/%s" sort)
              (if (eq sub :front) "/" ""))
            ".json?raw_json=1&limit=" (number-to-string reddigg-ui-limit)
            (unless (memq sort '(hot top controversial)) (format "&sort=%s" sort))
            (when (memq sort '(top controversial)) (format "&t=%s" scope))
            (when after (concat "&after=" after)))))

(defun reddigg-ui--user-path (user tab sort scope after)
  "Reddit path for USER's TAB (submitted or comments), SORT and SCOPE.
Not a sub's path with a prefix: a user listing answers `?sort=' and
`?t=' in the QUERY (checked through the bridge), while `/r/x/hot.json'
style segments are the 403 form (only top and controversial work)."
  (concat (format "/user/%s/%s" user (if (eq tab 'comments) "comments" "submitted"))
          ".json?raw_json=1&limit=" (number-to-string reddigg-ui-limit)
          (unless (eq sort 'hot) (format "&sort=%s" sort))
          (when (memq sort '(top controversial)) (format "&t=%s" scope))
          (when after (concat "&after=" after))))

;;;###autoload
(defun reddigg-ui-sub (sub &optional sort scope)
  "Open the listing of SUB (a name, or :front for the home feed)."
  (interactive (list (string-remove-prefix "r/" (read-string "Sub: "))))
  (reddigg-ui--note-entry)
  (let ((buf (get-buffer-create
              (if (eq sub :front) "*reddigg: frontpage*" (format "*reddigg: r/%s*" sub)))))
    (with-current-buffer buf
      (unless (derived-mode-p 'reddigg-ui-list-mode) (reddigg-ui-list-mode))
      (setq reddigg-ui--sub sub
            reddigg-ui--user nil
            reddigg-ui--sort (or sort reddigg-ui--sort)
            reddigg-ui--scope (or scope reddigg-ui--scope)))
    (switch-to-buffer buf)
    (unless (with-current-buffer buf reddigg-ui--posts)
      (reddigg-ui--load-posts buf))))

(defun reddigg-ui--load-posts (buf &optional append)
  (with-current-buffer buf
    (let ((after (and append reddigg-ui--after)))
      (setq reddigg-ui--loading t)
      (message "reddigg: loading...")
      (reddigg-ui--get
       (reddigg-ui--list-path reddigg-ui--sub reddigg-ui--sort reddigg-ui--scope after)
       (lambda (res)
         (when (buffer-live-p buf)
           (with-current-buffer buf
             (setq reddigg-ui--loading nil)
             (let ((data (gethash "data" res)))
               (setq reddigg-ui--after (gethash "after" data)
                     reddigg-ui--posts
                     (append (and append reddigg-ui--posts)
                             (mapcar (lambda (c) (gethash "data" c))
                                     (reddigg-ui--list (gethash "children" data)))))
               (reddigg-ui--render-list)
               (message "reddigg: %d %s" (length reddigg-ui--posts)
                        (if reddigg-ui--user "items" "posts"))))))
       (lambda (m)
         (when (buffer-live-p buf)
           (with-current-buffer buf (setq reddigg-ui--loading nil)))
         (message "reddigg: %s" m))))))

(defun reddigg-ui--media-tag (post)
  (cond ((eq (gethash "is_video" post) t)
         (format "video %s" (reddigg-ui--duration
                             (reddigg-ui--get-in post "secure_media" "reddit_video" "duration"))))
        ((eq (gethash "is_gallery" post) t)
         (format "gallery %d" (length (reddigg--gallery-urls post))))
        ((reddigg-ui--get-in post "preview" "images" 0 "variants" "gif") "gif")
        ((equal (gethash "post_hint" post) "image") "image")))

(defun reddigg-ui--prefetch-visible (win)
  "Prefetch the thumbnails of the rows just below WIN's window.
Scrolling then finds the picture already on disk instead of waiting
for it, which is most of what makes a listing feel fast."
  (when (and win (window-live-p win))
    (with-current-buffer (window-buffer win)
      (when (derived-mode-p 'reddigg-ui-list-mode)
        (save-excursion
          (goto-char (min (point-max) (or (window-end win) (point-max))))
          (let ((n 0) p)
            (while (and (< n 12) (setq p (reddigg-ui--next-start (point))))
              (goto-char p)
              (when-let* ((url (get-text-property p 'reddigg-ui-thumb-url)))
                (reddigg-ui--prefetch url))
              (cl-incf n)
              (goto-char (min (point-max) (1+ p))))))))))

(defun reddigg-ui--more-near (win)
  "Load the next page when WIN's window has reached the listing's end."
  (when (and win (window-live-p win))
    (with-current-buffer (window-buffer win)
      (when (and (derived-mode-p 'reddigg-ui-list-mode)
                 reddigg-ui--after
                 (not reddigg-ui--loading)
                 (< (point-min) (point-max)))
        (let ((end (or (window-end win) (point-max)))
              (last (save-excursion (goto-char (point-max))
                                    (reddigg-ui--item-start))))
          (when (>= end last)
            (reddigg-ui--load-posts (current-buffer) t)))))))

(defvar reddigg-ui--scroll-timer nil "Pending scroll work, if any.")

(defun reddigg-ui--on-scroll (win _start)
  "Keep pictures and the next page coming as a listing scrolls.
Scroll hooks run in the middle of redisplay, where `window-end' is not
reliable and starting work in the buffer is unsafe, so the work waits
for the next idle moment."
  (when (and (derived-mode-p 'reddigg-ui-list-mode)
             (not (and reddigg-ui--scroll-timer
                       (memq reddigg-ui--scroll-timer timer-list))))
    (let ((buffer (current-buffer)))
      (setq reddigg-ui--scroll-timer
            (run-at-time
             0.05 nil
             (lambda ()
               (setq reddigg-ui--scroll-timer nil)
               (when (and (buffer-live-p buffer)
                          (window-live-p win)
                          (eq (window-buffer win) buffer))
                 (with-current-buffer buffer
                   (reddigg-ui--prefetch-visible win)
                   (reddigg-ui--more-near win)))))))))

(add-hook 'window-scroll-functions #'reddigg-ui--on-scroll)

(defun reddigg-ui--render-list ()
  (let ((inhibit-read-only t)
        (id (let ((p (reddigg-ui--prop 'reddigg-ui-post))) (and p (gethash "id" p))))
        (hidden 0))
    (erase-buffer)
    (dolist (p reddigg-ui--posts)
      (let ((seen (reddigg-ui--seen-p (gethash "id" p))))
        (if (and seen reddigg-ui--hide-seen)
            (cl-incf hidden)
          (if (reddigg-ui--comment-p p)
              (reddigg-ui--insert-comment-row p seen)
            (reddigg-ui--insert-row p seen)))))
    (insert "\n"
            (apply #'propertize (if reddigg-ui--after "  > more" "  end of listing")
                   'face 'reddigg-ui-media
                   (if reddigg-ui--after
                       (list 'reddigg-ui-more-posts t 'mouse-face 'highlight
                             'help-echo "click or > for the next page")
                     nil))
            (if (> hidden 0)
                (propertize (format "        %d seen hidden (H)" hidden)
                            'face 'reddigg-ui-header-dim)
              "")
            "\n")
    (setq header-line-format
          (if reddigg-ui--user
              (reddigg-ui--header
               (format "u/%s · %s%s · %d %s"
                       reddigg-ui--user
                       reddigg-ui--tab
                       (if (memq reddigg-ui--sort '(top controversial))
                           (format " %s" reddigg-ui--scope) "")
                       (length reddigg-ui--posts)
                       (if (eq reddigg-ui--tab 'comments) "comments" "posts"))
               (reddigg-ui--hints (cons "RET open" #'reddigg-ui-user-ret)
                                  (cons (concat (reddigg-ui--key #'reddigg-ui-user-tab "t")
                                                (if (eq reddigg-ui--tab 'comments)
                                                    " submitted" " comments"))
                                        #'reddigg-ui-user-tab)
                                  (cons "S sort" #'reddigg-ui-sort)
                                  (cons "T scope" #'reddigg-ui-scope)
                                  (cons "O browser" #'reddigg-ui-user-browse)))
            (reddigg-ui--header
             (format "%s · %s%s · %d posts"
                     (if (eq reddigg-ui--sub :front) "frontpage" (concat "r/" reddigg-ui--sub))
                     reddigg-ui--sort
                     (if (memq reddigg-ui--sort '(top controversial))
                         (format " %s" reddigg-ui--scope) "")
                     (length reddigg-ui--posts))
             (if reddigg-ui--hide-seen
                 (reddigg-ui--hints (cons "n/p" #'reddigg-ui-next)
                                    (cons "RET open" #'reddigg-ui-list-open)
                                    (cons (concat (reddigg-ui--key #'reddigg-ui-peek-image "i")
                                                  " peek")
                                          #'reddigg-ui-peek-image)
                                    (cons "I view" #'reddigg-ui-view-image)
                                    (cons (reddigg-ui--save-label)
                                          #'reddigg-ui-save-image)
                                    (cons "H show seen" #'reddigg-ui-toggle-hide-seen))
               (reddigg-ui--hints (cons "n/p" #'reddigg-ui-next)
                                  (cons "RET open" #'reddigg-ui-list-open)
                                  (cons (concat (reddigg-ui--key #'reddigg-ui-peek-image "i")
                                                " peek")
                                        #'reddigg-ui-peek-image)
                                  (cons "I view" #'reddigg-ui-view-image)
                                  (cons (reddigg-ui--save-label)
                                        #'reddigg-ui-save-image)
                                  (cons "S sort" #'reddigg-ui-sort)
                                  (cons "T scope" #'reddigg-ui-scope))))))
    (goto-char (point-min))
    (if-let* ((m (and id (text-property-search-forward 'reddigg-ui-pid id #'equal))))
        (goto-char (prop-match-beginning m))
      (reddigg-ui--snap))
    (reddigg-ui--prefetch-visible (get-buffer-window (current-buffer) t))))

(defun reddigg-ui--insert-row (post seen)
  "Insert POST's row; SEEN dims the title."
  (let* ((start (point))
         (spec (reddigg-ui--thumb-spec post))
         (column (reddigg-ui--text-column))
         (cell (reddigg-ui--insert-thumb (car-safe spec)))
         (title-start (point))
         (flair (gethash "link_flair_text" post))
         (media (reddigg-ui--media-tag post)))
    (insert (propertize (gethash "title" post)
                        'face (if seen 'reddigg-ui-seen 'reddigg-ui-title))
            (if (and flair (not (string-empty-p flair)))
                (propertize (format "  [%s]" flair) 'face 'reddigg-ui-meta) "")
            (if (eq (gethash "over_18" post) t) (propertize "  NSFW" 'face 'error) ""))
    (put-text-property title-start (point) 'wrap-prefix (reddigg-ui--px column))
    (put-text-property title-start (point) 'reddigg-ui-title-region t)
    (insert "\n" (reddigg-ui--px column)
            (propertize (format "%s" (reddigg-ui--num (gethash "score" post)))
                        'face 'reddigg-ui-score)
            (propertize " ▲  " 'face 'reddigg-ui-meta)
            (reddigg-ui--author-button (or (gethash "author" post) "[deleted]"))
            (propertize (format "  %s  %s comments"
                                (reddigg-ui--age (gethash "created_utc" post))
                                (reddigg-ui--num (gethash "num_comments" post)))
                        'face 'reddigg-ui-meta)
            (if (or (eq reddigg-ui--sub :front) reddigg-ui--user)
                (concat "  " (propertize (format "r/%s" (gethash "subreddit" post))
                                         'face 'reddigg-ui-sub))
              "")
            (if media
                (concat "  " (propertize (format "[%s]" media) 'face 'reddigg-ui-media))
              "")
            "\n")
    (reddigg-ui--mark-item start (point) 'reddigg-ui-post post
                           'reddigg-ui-pid (gethash "id" post)
                           'reddigg-ui-thumb-url (car-safe spec)
                           'mouse-face 'highlight
                           'help-echo "RET open · i peek · I view")
    cell))

(defun reddigg-ui--dim-row ()
  "Dim the title of the row at point (the post was just opened)."
  (let ((inhibit-read-only t)
        (b (reddigg-ui--item-start)))
    (save-excursion
      (goto-char b)
      (let ((s (next-single-property-change b 'reddigg-ui-title-region))
            (e (next-single-property-change
                b 'reddigg-ui-title-region nil (line-end-position))))
        (ignore e)
        (when s
          (put-text-property s (or (next-single-property-change
                                    s 'reddigg-ui-title-region nil (line-end-position))
                                   (line-end-position))
                             'face 'reddigg-ui-seen))))))

(defun reddigg-ui--goto-post-row (id)
  "Move point in this listing to the row of post ID, when it is loaded."
  (when id
    (save-excursion
      (goto-char (point-min))
      (when-let* ((m (text-property-search-forward 'reddigg-ui-pid id #'equal)))
        (goto-char (prop-match-beginning m))
        (reddigg-ui--dim-row)
        t))))

(defun reddigg-ui-list-open ()
  "Open the post at point, full frame."
  (interactive)
  (let ((post (reddigg-ui--prop 'reddigg-ui-post)))
    (unless post (user-error "No post here"))
    (reddigg-ui--dim-row)
    (reddigg-ui--open-post post (current-buffer))))

(defun reddigg-ui-more-posts ()
  "Load the next page of posts."
  (interactive)
  (if reddigg-ui--after
      (reddigg-ui--load-posts (current-buffer) t)
    (message "end of listing")))

(defun reddigg-ui-toggle-hide-seen ()
  "Hide or show posts already read."
  (interactive)
  (setq reddigg-ui--hide-seen (not reddigg-ui--hide-seen))
  (reddigg-ui--render-list))

(defun reddigg-ui--read-scope ()
  (intern (completing-read "Scope: " '("hour" "day" "week" "month" "year" "all")
                           nil t nil nil (symbol-name reddigg-ui--scope))))

(defun reddigg-ui-sort (sort)
  "Reload with SORT (asks for the scope of top and controversial)."
  (interactive (list (intern (completing-read "Sort: " '("hot" "new" "top" "rising" "controversial")
                                              nil t nil nil (symbol-name reddigg-ui--sort)))))
  (setq reddigg-ui--sort sort)
  (when (memq sort '(top controversial))
    (setq reddigg-ui--scope (reddigg-ui--read-scope)))
  (setq reddigg-ui--posts nil reddigg-ui--after nil)
  (reddigg-ui--load-posts (current-buffer)))

(defun reddigg-ui-scope (scope)
  "Set the time SCOPE (top and controversial sorts) and reload."
  (interactive (list (reddigg-ui--read-scope)))
  (setq reddigg-ui--scope scope)
  (unless (memq reddigg-ui--sort '(top controversial))
    (setq reddigg-ui--sort 'top))
  (setq reddigg-ui--posts nil reddigg-ui--after nil)
  (reddigg-ui--load-posts (current-buffer)))

;;;; user pages
;;
;; A profile is a listing with a different path: `/user/NAME/submitted.json'
;; or `/comments.json', sorted with query parameters.  Two things do not
;; carry over from a sub's listing: the submitted tab mixes the posts a
;; user made on their profile (`r/u_NAME', a t3 like any other) with the
;; comments they wrote elsewhere (a t1, which has no title, no thumbnail
;; and no score worth a post row), so a comment gets a row of its own.

(defun reddigg-ui--read-user ()
  "Prompt for a user name, without its `u/' prefix."
  (let ((s (string-trim (read-string "User: "))))
    (string-remove-prefix "u/" (string-remove-prefix "/u/" s))))

(defun reddigg-ui--comment-p (thing)
  "Non-nil when THING is a comment rather than a post.
A t1 has a body and no title; profile posts and every t3 have a title."
  (and (hash-table-p thing)
       (null (gethash "title" thing))
       (or (gethash "body" thing) (gethash "link_title" thing)
           (gethash "parent_id" thing))
       t))

;;;###autoload
(defun reddigg-ui-user (name &optional tab)
  "Open NAME's profile: their submitted posts, or their comments with TAB."
  (interactive (list (reddigg-ui--read-user)))
  (let* ((name (string-trim (string-remove-prefix "u/" (string-remove-prefix "/u/" name))))
         (tab (or tab 'submitted)))
    (when (string-empty-p name) (user-error "No user"))
    (reddigg-ui--note-entry)
    (let ((buf (get-buffer-create (format "*reddigg: u/%s*" name))))
      (with-current-buffer buf
        (unless (derived-mode-p 'reddigg-ui-user-mode) (reddigg-ui-user-mode))
        (unless (and (equal reddigg-ui--user name)
                     (eq reddigg-ui--tab tab)
                     reddigg-ui--posts)
          (setq reddigg-ui--sub nil
                reddigg-ui--user name
                reddigg-ui--tab tab
                reddigg-ui--posts nil
                reddigg-ui--after nil)))
      (switch-to-buffer buf)
      (with-current-buffer buf
        ;; The header says which tab is loading before the answer is here;
        ;; a page that already has its items is just redrawn.
        (reddigg-ui--render-list)
        (unless reddigg-ui--posts
          (reddigg-ui--load-posts buf))))))

(defun reddigg-ui-user-tab ()
  "Switch this user page between submitted posts and comments."
  (interactive)
  (unless reddigg-ui--user (user-error "Not a user page"))
  (setq reddigg-ui--tab (if (eq reddigg-ui--tab 'comments) 'submitted 'comments)
        reddigg-ui--posts nil
        reddigg-ui--after nil)
  (reddigg-ui--render-list)
  (reddigg-ui--load-posts (current-buffer)))

(defun reddigg-ui-user-browse ()
  "Open this user's profile in the browser."
  (interactive)
  (unless reddigg-ui--user (user-error "Not a user page"))
  (browse-url (format "https://old.reddit.com/user/%s" reddigg-ui--user)))

(defun reddigg-ui-user-ret ()
  "Open the thread the comment at point answers, or the post at point."
  (interactive)
  (if-let* ((c (reddigg-ui--prop 'reddigg-ui-comment)))
      (progn
        (reddigg-ui--dim-row)
        (reddigg-ui-post (gethash "permalink" c)))
    (reddigg-ui-list-open)))

(defun reddigg-ui--insert-comment-row (thing seen)
  "Insert a row for comment THING in a user's comments tab; SEEN dims it."
  (let* ((start (point))
         (body (or (gethash "body" thing) ""))
         (line (car (split-string body "\n")))
         (title (if (> (length line) 160) (concat (substring line 0 160) "…") line))
         (column (reddigg-ui--text-column))
         (link (or (gethash "link_title" thing) "")))
    (insert (propertize title 'face (if seen 'reddigg-ui-seen 'reddigg-ui-title)))
    (put-text-property start (point) 'wrap-prefix (reddigg-ui--px column))
    (put-text-property start (point) 'reddigg-ui-title-region t)
    (insert "\n" (reddigg-ui--px column)
            (propertize (format "%s" (reddigg-ui--num (gethash "score" thing)))
                        'face 'reddigg-ui-score)
            (propertize " ▲  " 'face 'reddigg-ui-meta)
            (reddigg-ui--author-button (or (gethash "author" thing) "[deleted]"))
            (propertize (format "  %s  on %s"
                                (reddigg-ui--age (gethash "created_utc" thing))
                                (truncate-string-to-width link 60 nil nil "…"))
                        'face 'reddigg-ui-meta)
            (when-let* ((sub (gethash "subreddit" thing)))
              (concat "  " (propertize (format "r/%s" sub) 'face 'reddigg-ui-sub)))
            "\n")
    (reddigg-ui--mark-item start (point) 'reddigg-ui-comment thing
                           'reddigg-ui-pid (gethash "id" thing)
                           'mouse-face 'highlight
                           'help-echo "RET open the thread")
    (insert "\n")))

;;;; links, media, images
;;
;; State of the pane and the viewer, read by the copy and save commands
;; below before their modes are defined: declared here, not with them.
(defvar reddigg-ui--peek-post)
(defvar reddigg-ui--peek-url)
(defvar reddigg-ui--img-url)

;; The author is a link to their page: `u/name' carries the name and a
;; mouse map, so a click opens the page of the author CLICKED (the row
;; under the cursor is not always the row at point).

(defun reddigg-ui--author-button (name &optional face)
  "The username NAME as clickable `u/name' text, or nil for NAME nil."
  (when name
    (let ((s (propertize (format "u/%s" name)
                         'face (or face 'reddigg-ui-author)
                         'mouse-face 'highlight
                         'help-echo "click or u: this user's page"
                         'reddigg-ui-author-name (unless (equal name "[deleted]") name))))
      (when (get-text-property 0 'reddigg-ui-author-name s)
        (let ((m (make-sparse-keymap)))
          (define-key m [mouse-1] #'reddigg-ui--mouse-author)
          (add-text-properties 0 (length s) (list 'keymap m) s)))
      s)))

(defun reddigg-ui--mouse-author (event)
  "Open the page of the author clicked in EVENT."
  (interactive "e")
  (let* ((pos (event-start event))
         (win (posn-window pos))
         (pt (posn-point pos)))
    (unless (windowp win) (user-error "Nothing here"))
    (with-selected-window win
      (with-current-buffer (window-buffer win)
        (let ((name (and (integer-or-marker-p pt)
                         (get-text-property pt 'reddigg-ui-author-name))))
          (if name (reddigg-ui-user name) (reddigg-ui-user-at-point)))))))

(defun reddigg-ui--comment-author ()
  "Author of the comment at point in a post, or nil."
  (when (derived-mode-p 'reddigg-ui-post-mode)
    (when-let* ((h (reddigg-ui--cmt-header)))
      (let ((data (get-text-property h 'reddigg-ui-cdata)))
        (when (hash-table-p data)
          (let ((name (gethash "author" data)))
            (and name (not (equal name "[deleted]")) name)))))))

(defun reddigg-ui--author-at-point ()
  "The username the content at point belongs to, or nil."
  (or (reddigg-ui--comment-author)
      (let ((c (reddigg-ui--prop 'reddigg-ui-comment)))
        (and (hash-table-p c)
             (let ((name (gethash "author" c)))
               (and name (not (equal name "[deleted]")) name))))
      (let ((post (reddigg-ui--current-post)))
        (and (hash-table-p post)
             (let ((name (gethash "author" post)))
               (and name (not (equal name "[deleted]")) name))))
      (get-text-property (point) 'reddigg-ui-author-name)))

(defun reddigg-ui-user-at-point ()
  "Open the user page of the author here."
  (interactive)
  (let ((name (cond ((derived-mode-p 'reddigg-ui-image-mode)
                     (let ((post (nth 1 (reddigg-ui--image-entry))))
                       (and (hash-table-p post) (gethash "author" post))))
                    ((derived-mode-p 'reddigg-ui-peek-mode)
                     (and (hash-table-p reddigg-ui--peek-post)
                          (gethash "author" reddigg-ui--peek-post)))
                    (t (reddigg-ui--author-at-point)))))
    (when (member name '(nil "[deleted]"))
      (user-error "No author here"))
    (reddigg-ui-user name)))

(defun reddigg-ui--permalink-at-point ()
  "Reddit path of the comment at point in a post, else of the post."
  (or (when (derived-mode-p 'reddigg-ui-post-mode)
        (when-let* ((h (reddigg-ui--cmt-header)))
          (let ((data (get-text-property h 'reddigg-ui-cdata)))
            (and (hash-table-p data) (gethash "permalink" data)))))
      (let ((c (reddigg-ui--prop 'reddigg-ui-comment)))
        (and (hash-table-p c) (gethash "permalink" c)))
      (let ((post (if (derived-mode-p 'reddigg-ui-peek-mode)
                      reddigg-ui--peek-post
                    (reddigg-ui--current-post))))
        (and (hash-table-p post) (gethash "permalink" post)))))

(defun reddigg-ui-copy-link ()
  "Copy the reddit link of this post, or of the comment at point."
  (interactive)
  (let ((path (or (reddigg-ui--permalink-at-point) (user-error "No post here"))))
    (let ((u (if (string-prefix-p "http" path) path
               (concat "https://www.reddit.com" path))))
      (kill-new u)
      (message "%s" u))))

(defun reddigg-ui-copy-media-link ()
  "Copy the URL of the picture here."
  (interactive)
  (let ((url (cond ((derived-mode-p 'reddigg-ui-image-mode)
                    (or reddigg-ui--img-url (nth 0 (reddigg-ui--image-entry))))
                   ((derived-mode-p 'reddigg-ui-peek-mode) reddigg-ui--peek-url)
                   (t (cdr (reddigg-ui--picture-at-point))))))
    (unless url (user-error "No picture here"))
    (kill-new url)
    (message "%s" url)))

;;;; saving
;;
;; A saved picture is the ORIGINAL behind the preview on screen: the 1080
;; ladder is what reading costs, a file is worth the pixels the
;; photographer uploaded, and the original is one download away (the
;; viewer's `f' already fetches it).  The bytes land in the thumbnail
;; cache first (`--ensure-file', one file per URL by md5) and are copied
;; out under a name made from the title and the post id.  A video never
;; goes through that cache: mpv streams reddit's DASH manifest, and
;; yt-dlp is what can write a file with sound in it.

(defun reddigg-ui--save-ext (url default)
  "File extension for URL, or DEFAULT when it has none worth keeping."
  (let* ((path (if (stringp url) (car (split-string url "[?#]")) ""))
         (ext (and (string-match "\\.\\([A-Za-z0-9]+\\)\\'" path)
                   (downcase (match-string 1 path)))))
    (cond ((member ext '("jpeg" "jpe")) "jpg")
          ((member ext '("jpg" "png" "gif" "webp" "mp4" "webm")) ext)
          (t default))))

(defun reddigg-ui--save-name (post &optional suffix ext)
  "A file name for POST's media: its title, its id, SUFFIX, EXT.
Everything a shell or a file manager chokes on becomes a space, and a
very long title is cut: the id keeps the name unique anyway."
  (let* ((title (or (and (hash-table-p post) (gethash "title" post))
                    (and (hash-table-p post) (gethash "link_title" post))
                    "reddit"))
         (id (and (hash-table-p post) (gethash "id" post)))
         (clean (string-trim
                 (replace-regexp-in-string
                  "[ \t\n]+" " "
                  (replace-regexp-in-string "[/\\\\:*?\"<>|[:cntrl:]]+" " " title))
                 "[ \t\n]+" "[ \t\n]+"))
         (short (string-trim (truncate-string-to-width clean 70 nil nil ""))))
    (concat (if (string-empty-p short) "reddit" short)
            (if id (format " [%s]" id) "")
            (if suffix (format "-%d" suffix) "")
            "." (or ext "jpg"))))

(defun reddigg-ui--save-dir (dir)
  "DIR as an absolute directory name."
  (file-name-as-directory (expand-file-name dir)))

(defun reddigg-ui--image-target ()
  "The (POST . URL) picture to save from this buffer."
  (cond
   ((derived-mode-p 'reddigg-ui-image-mode)
    (let ((entry (reddigg-ui--image-entry)))
      (cons (nth 1 entry) (or reddigg-ui--img-url (nth 0 entry)))))
   ((derived-mode-p 'reddigg-ui-peek-mode)
    (cons reddigg-ui--peek-post reddigg-ui--peek-url))
   (t (reddigg-ui--picture-at-point))))

(defun reddigg-ui--original (post url)
  "URL's full-size version in POST, or URL when it has none."
  (or (and post (reddigg-ui--original-url post url)) url))

(defun reddigg-ui--copy-out (url file done)
  "Get URL's bytes and write them to FILE; call DONE with the success.
The download goes through the cache queue, so saving behind a listing of
thumbnails does not open a second kind of connection."
  (reddigg-ui--ensure-file
   url
   (lambda (ok)
     (funcall done
              (and ok
                   (condition-case err
                       (progn
                         (make-directory (file-name-directory file) t)
                         (copy-file (reddigg-ui--image-file url) file t)
                         t)
                     (error (message "reddigg: %s" (error-message-string err))
                            nil)))))))

(defun reddigg-ui-save-image (&optional every)
  "Save the picture here, the original behind the preview.
With prefix EVERY, ask for a directory and save every picture of the
post into it."
  (interactive "P")
  (let* ((target (reddigg-ui--image-target))
         (post (car target))
         (url (cdr target)))
    (unless url (user-error "No picture here"))
    (if (not every)
        (let* ((full (reddigg-ui--original post url))
               (file (read-file-name "Save image: "
                                     (reddigg-ui--save-dir reddigg-ui-save-image-dir)
                                     nil nil
                                     (reddigg-ui--save-name
                                      post nil (reddigg-ui--save-ext full "jpg")))))
          (reddigg-ui--copy-out
           full file
           (lambda (ok) (message (if ok "saved %s" "could not save %s") file))))
      (let* ((urls (mapcar (lambda (u) (reddigg-ui--original post u))
                           (reddigg-ui--post-image-urls post)))
             (total (length urls)))
        (unless urls (user-error "No picture in this post"))
        (let ((dir (read-directory-name "Save images in: "
                                        (reddigg-ui--save-dir reddigg-ui-save-image-dir))))
          (cl-labels ((one (rest index)
                        (if (null rest)
                            (message "reddigg: %d image%s in %s"
                                     total (if (= total 1) "" "s") dir)
                          (let ((file (expand-file-name
                                       (reddigg-ui--save-name
                                        post (if (> total 1) (1+ index) nil)
                                        (reddigg-ui--save-ext (car rest) "jpg"))
                                       dir)))
                            (reddigg-ui--copy-out
                             (car rest) file
                             (lambda (_ok) (one (cdr rest) (1+ index))))))))
            (one urls 0)))))))

(defun reddigg-ui--video-post ()
  "The post whose video to save from this buffer, or nil."
  (cond ((derived-mode-p 'reddigg-ui-image-mode) (nth 1 (reddigg-ui--image-entry)))
        ((derived-mode-p 'reddigg-ui-peek-mode) reddigg-ui--peek-post)
        (t (reddigg-ui--current-post))))

(defun reddigg-ui-save-video ()
  "Save this post's video with yt-dlp, sound included."
  (interactive)
  (let* ((post (or (reddigg-ui--video-post) (user-error "No post here")))
         (url (or (reddigg-ui--video-url post) (user-error "No video in this post")))
         (file (read-file-name "Save video: "
                               (reddigg-ui--save-dir reddigg-ui-save-video-dir)
                               nil nil (reddigg-ui--save-name post nil "mp4"))))
    (make-directory (file-name-directory file) t)
    (let ((buf (get-buffer-create "*reddigg yt-dlp*"))
          proc)
      (setq proc
            (make-process
             :name "reddigg-yt-dlp"
             :buffer buf
             :command (list reddigg-ui-yt-dlp "--no-playlist" "--no-progress"
                            ;; best video plus best audio: the DASH
                            ;; manifest has them apart, and `-f best'
                            ;; would take the muxed fallback (silent).
                            "-f" "bv*+ba/b" "--merge-output-format" "mp4"
                            "-o" file url)))
      (message "reddigg: downloading the video...")
      (set-process-sentinel
       proc
       (lambda (p _ev)
         (when (memq (process-status p) '(exit signal))
           (if (and (eq (process-status p) 'exit) (zerop (process-exit-status p)))
               (message "reddigg: saved %s" file)
             (message "reddigg: yt-dlp failed, see *reddigg yt-dlp*"))))))))

(defun reddigg-ui--image-url-p (url)
  (and (stringp url)
       (string-match-p "\\`https://\\(?:i\\.redd\\.it\\|i\\.imgur\\.com\\|preview\\.redd\\.it\\)/[^ ?]+\\.\\(?:jpe?g\\|png\\|gif\\|webp\\)" url)))

(defun reddigg-ui--original-url (post url)
  "The full-size counterpart of URL in POST, or nil.
Reddit's preview ladder stops at 1080 wide, which is why the post's own
link and the gallery item behind the preview are still worth reaching
for: they are the multi-megabyte originals, fetched only when the
viewer is asked for natural size.  Nil means URL is the best there is:
a gif (reddit's gif source is the file itself), a direct image link
with no preview, or a URL this post does not own (an image linked in a
comment)."
  (when (and (hash-table-p post) (stringp url)
             (member url (reddigg-ui--post-image-urls post)))
    (let* ((img0 (reddigg-ui--get-in post "preview" "images" 0))
           (source (and img0 (reddigg-ui--get-in img0 "source" "url")))
           (gif (and img0 (reddigg-ui--get-in img0 "variants" "gif" "source" "url")))
           (direct (gethash "url" post))
           (gallery (and (eq (gethash "is_gallery" post) t)
                         (reddigg-ui--gallery-urls post)))
           (index (and gallery (seq-position gallery url #'equal))))
      (cond
       ((equal url gif) nil)
       (index
        ;; Gallery order is the same in both lists: the nth preview is
        ;; the nth original.  A gif's original may be an mp4 this viewer
        ;; cannot decode, so it has to still look like a picture.
        (let ((full (nth index (reddigg--gallery-urls post))))
          (and full (not (equal full url))
               (reddigg-ui--image-url-p full)
               full)))
       ((and (reddigg-ui--image-url-p direct) (not (equal direct url))) direct)
       ((and source (not (equal source url))) source)))))

(defun reddigg-ui--post-image-urls (post)
  "Image URLs to show for POST: gallery, direct image, gif, or its preview."
  (when post
    (let* ((url (gethash "url" post))
           (img0 (reddigg-ui--get-in post "preview" "images" 0))
           (gif (and img0 (reddigg-ui--get-in img0 "variants" "gif" "source" "url")))
           (res (and img0 (reddigg-ui--list (gethash "resolutions" img0))))
           (fit (and res (or (car (last (seq-filter
                                         (lambda (r) (<= (or (gethash "width" r) 0)
                                                         reddigg-ui-image-width))
                                         res)))
                             (car res)))))
      ;; A preview resolution before the post's own link: the link is
      ;; usually the multi-megabyte original.
      (cond ((eq (gethash "is_gallery" post) t) (reddigg-ui--gallery-urls post))
            (gif (list gif))
            (fit (list (gethash "url" fit)))
            ((reddigg-ui--image-url-p url) (list url))
            (img0 (list (reddigg-ui--get-in img0 "source" "url")))))))

(defun reddigg-ui--video-url (post)
  "A URL mpv/yt-dlp can play for POST, or nil.
The DASH manifest goes first: v.redd.it answers the HLS playlist with
403 (S3 AccessDenied, checked from the PC and from the mac) while
DASHPlaylist.mpd works and carries both the video and the audio, which
is why the CMAF `fallback_url' alone would save a silent file."
  (or (reddigg-ui--get-in post "secure_media" "reddit_video" "dash_url")
      (reddigg-ui--get-in post "media" "reddit_video" "dash_url")
      (reddigg-ui--get-in post "secure_media" "reddit_video" "hls_url")
      (reddigg-ui--get-in post "media" "reddit_video" "hls_url")
      (reddigg-ui--get-in post "secure_media" "reddit_video" "fallback_url")
      (let ((u (gethash "url" post)))
        (and (not (eq (gethash "is_self" post) t))
             (stringp u)
             (or (equal (gethash "post_hint" post) "rich:video")
                 (string-match-p "youtu\\|streamable\\|v\\.redd\\.it\\|gfycat\\|redgifs\\|vimeo\\|twitch\\|\\.mp4\\'" u))
             u))))

(defun reddigg-ui--mpv (url)
  "Play URL in mpv (yt-dlp resolves it), without taking focus."
  (start-process "reddigg-mpv" nil "mpv" "--wayland-app-id=mpv-pi" url)
  (message "reddigg: playing %s" url))

(defun reddigg-ui--current-post ()
  (cond ((derived-mode-p 'reddigg-ui-post-mode) reddigg-ui--post)
        (t (reddigg-ui--prop 'reddigg-ui-post))))

(defun reddigg-ui-play ()
  "Play the video of this post."
  (interactive)
  (let* ((p (or (reddigg-ui--current-post) (user-error "No post here")))
         (u (or (reddigg-ui--video-url p) (user-error "No video in this post"))))
    (funcall reddigg-ui-player-function u)))

(defun reddigg-ui-browse ()
  "Open the post in the browser (its link, or its reddit page).
On a comment row of a user page there is no post here: the thread the
comment answers is what to open."
  (interactive)
  (let* ((c (reddigg-ui--prop 'reddigg-ui-comment))
         (p (reddigg-ui--current-post)))
    (cond
     (p (let ((u (gethash "url" p)))
          (browse-url (if (or (eq (gethash "is_self" p) t) (not (stringp u)))
                          (concat "https://old.reddit.com" (gethash "permalink" p))
                        u))))
     ((hash-table-p c)
      (browse-url (concat "https://old.reddit.com" (gethash "permalink" c))))
     (t (user-error "No post here")))))

;;;; the image viewer
;;
;; One buffer that takes the frame, shows an image at fit or natural
;; size and walks a list of them with the arrows: the gallery of the
;; post you came from, then the images of the listing's other posts.  q
;; puts the frame back exactly as it was; the post keeps its state, so
;; nothing reloads.  The image is decoded from the same disk cache the
;; thumbnails use, so walking a listing's pictures costs no requests.
;;
;; Fit and zoom work on the preview (1080 wide, a fraction of the
;; bytes).  Asking for natural size on a picture that has a bigger
;; version fetches the original behind the preview already on screen,
;; because that is the only way to see the pixels the photo actually
;; has; nothing downloads an original that nobody asked for.

(defcustom reddigg-ui-image-max-height 0.85
  "Tallest a post's inline image may be, as a fraction of the window."
  :type 'float)

(defvar-local reddigg-ui--img-entries nil
  "Entries (URL POST TOTAL ORIGINAL) the viewer walks.")
(defvar-local reddigg-ui--img-index 0 "Index into `reddigg-ui--img-entries'.")
(defvar-local reddigg-ui--img-fit t "Non-nil: scale to the window, else natural size.")
(defvar-local reddigg-ui--img-zoom 1.0 "Multiplier on the fit size.")
(defvar-local reddigg-ui--img-image nil "The image object on screen.")
(defvar-local reddigg-ui--img-gen 0 "Bumped per draw so a late fetch cannot paint.")
(defvar-local reddigg-ui--img-caps nil "Pixel caps the image on screen was made for.")
(defvar-local reddigg-ui--img-restore nil "Window configuration q puts back.")
(defvar-local reddigg-ui--img-point nil "Marker in the buffer the viewer came from.")
(defvar-local reddigg-ui--img-url nil "URL of the picture on screen.")
(defvar-local reddigg-ui--img-original nil "Non-nil when the picture on screen is the original.")
(defvar-local reddigg-ui--img-loading nil
  "Non-nil while an original downloads behind the preview.")
(defvar-local reddigg-ui--img-want nil
  "Hash of the preview URLs this viewer session wants at full size.")

(defun reddigg-ui--image-entries (post)
  "Entries (URL POST TOTAL ORIGINAL) for all of POST's images."
  (let ((urls (reddigg-ui--post-image-urls post)))
    (mapcar (lambda (u) (list u post (length urls)
                             (reddigg-ui--original-url post u)))
            urls)))

(defun reddigg-ui--same-post-p (a b)
  "Non-nil when A and B are the same reddit post.
The post page fetches its own copy of the JSON, so the listing's hash
table for it is a different object with the same id."
  (and (hash-table-p a) (hash-table-p b)
       (equal (gethash "id" a) (gethash "id" b))
       (gethash "id" a) t))

;; The pane's own state, declared with the pane further down: opening
;; the viewer from it walks the listing it follows.
(defvar reddigg-ui--peek-from)

(defun reddigg-ui--image-context (post &optional url)
  "Entries to walk for POST, and the index of its first image.
A post opened from a listing gets the loaded listing's other posts too,
in their order, so the arrows keep reading pictures after the gallery.
URL, when given, starts at that picture; a picture the post does not
own (an image linked in a comment) is added before the post's own.  A
nil POST with URL walks that one picture alone."
  (if (null post)
      (cons (list (list url nil 1 nil)) 0)
    (let* ((listing (cond ((derived-mode-p 'reddigg-ui-post-mode) reddigg-ui--from)
                          ((derived-mode-p 'reddigg-ui-list-mode) (current-buffer))
                          ;; The pane knows the listing it follows.
                          ((derived-mode-p 'reddigg-ui-peek-mode)
                           reddigg-ui--peek-from)))
           (posts (if (and listing (buffer-live-p listing))
                      (buffer-local-value 'reddigg-ui--posts listing)
                    (list post)))
           (entries (apply #'append (mapcar #'reddigg-ui--image-entries posts)))
           (start (or (seq-position entries post (lambda (e p)
                                                   (reddigg-ui--same-post-p (nth 1 e) p)))
                      0)))
      (unless (and entries (reddigg-ui--same-post-p (nth 1 (nth start entries)) post))
        ;; The post is not one of the listing's (a permalink, say).
        (setq entries (reddigg-ui--image-entries post)
              start 0))
      (if (null url)
          (cons entries start)
        (if-let* ((at (seq-position entries url (lambda (e u) (equal (nth 0 e) u)))))
            (cons entries at)
          (let ((entry (list url post 1 (reddigg-ui--original-url post url))))
            (cons (append (seq-take entries start) (list entry) (seq-drop entries start))
                  start)))))))

(defun reddigg-ui--image-caps (win zoom fit)
  "Pixel caps (WIDTH . HEIGHT) for an image in WIN, or nil for natural."
  (when fit
    (cons (max 1 (round (* (window-body-width win t) (or zoom 1.0))))
          (max 1 (round (* (window-body-height win t) (or zoom 1.0)))))))

(defun reddigg-ui--select-page-window ()
  "Select a window that may take the whole frame.
The peek pane is a side window, and `delete-other-windows' refuses to
make one the only window, so opening the viewer from inside the pane
has to land on the page's own window first."
  (when (window-parameter (selected-window) 'window-side)
    (when-let* ((win (seq-find (lambda (w)
                                 (null (window-parameter w 'window-side)))
                               (window-list nil 'no-minibuffer))))
      (select-window win))))

(defun reddigg-ui--view-image (post &optional url)
  "Show one of POST's images in the full-frame viewer.
With URL, start there; else at POST's first image (or the gallery image
the post page is on).  POST nil with URL shows that one picture alone."
  (let* ((ctx (reddigg-ui--image-context post url))
         (entries (car ctx))
         (start (cdr ctx))
         (buf (get-buffer-create "*reddigg image*")))
    (unless (and entries (nth 0 (nth start entries)))
      (user-error "No image in this post"))
    (let ((config (current-window-configuration))
          (pt (point-marker)))
      (with-current-buffer buf
        (unless (derived-mode-p 'reddigg-ui-image-mode) (reddigg-ui-image-mode))
        (setq reddigg-ui--img-entries entries
              reddigg-ui--img-index (max 0 (or start 0))
              reddigg-ui--img-fit t
              reddigg-ui--img-zoom 1.0
              reddigg-ui--img-want (make-hash-table :test 'equal)
              reddigg-ui--img-url nil
              reddigg-ui--img-original nil
              reddigg-ui--img-loading nil
              reddigg-ui--img-restore config
              reddigg-ui--img-point pt))
      ;; Outside the `with-current-buffer': switching here leaves the
      ;; window (and the next command) on the viewer, not on the page.
      (reddigg-ui--select-page-window)
      (switch-to-buffer buf)
      (delete-other-windows)
      (reddigg-ui--image-draw))))

(defun reddigg-ui--image-full-p (url)
  "Non-nil when this viewer session wants URL at its own pixel size."
  (and url reddigg-ui--img-want (gethash url reddigg-ui--img-want)))

(defun reddigg-ui--image-blank (text)
  "Erase the viewer and show TEXT."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert (propertize text 'face 'reddigg-ui-meta))))

(defun reddigg-ui--image-unpan (win)
  "Scroll WIN back to the picture's top left corner."
  (when (windowp win)
    (ignore-errors
      (set-window-hscroll win 0)
      (set-window-vscroll win 0 t))))

(defun reddigg-ui--image-paint (buf img url gen)
  "Put IMG (from URL) on screen, when that draw is still the current one.
A nil IMG means the bytes could not be decoded: say so in its place."
  (when (and (buffer-live-p buf)
             (equal (buffer-local-value 'reddigg-ui--img-gen buf) gen)
             (equal (buffer-local-value 'reddigg-ui--img-url buf) url))
    (with-current-buffer buf
      (reddigg-ui--image-place img url))))

(defun reddigg-ui--image-draw (&optional win)
  "Draw the current entry at the current size, measured on WIN."
  (let* ((entry (reddigg-ui--image-entry))
         (url (and entry (nth 0 entry)))
         (orig (and entry (nth 3 entry)))
         (full (and orig (reddigg-ui--image-full-p url)))
         (shown (if full orig url))
         (buf (current-buffer))
         (gen (cl-incf reddigg-ui--img-gen))
         (win (or win (get-buffer-window buf t)))
         (caps (reddigg-ui--image-caps win reddigg-ui--img-zoom reddigg-ui--img-fit))
         (props (when caps (list :max-width (car caps) :max-height (cdr caps)))))
    (unless url (user-error "No image to show"))
    (reddigg-ui--stop-animation reddigg-ui--img-image)
    (reddigg-ui--image-unpan win)
    (setq reddigg-ui--img-caps caps
          reddigg-ui--img-url shown
          reddigg-ui--img-original (and full t)
          reddigg-ui--img-loading nil)
    (setq header-line-format (reddigg-ui--image-header entry))
    (reddigg-ui--image-blank "loading...")
    (reddigg-ui--load-image
     shown
     (lambda (img) (reddigg-ui--image-paint buf img shown gen))
     (not full)
     props
     ;; Jump the download queue: the picture on screen must not wait
     ;; behind the forty thumbnails the listing asked for.
     t)))

(defun reddigg-ui--image-place (img url)
  "Put IMG (from URL) on the viewer's first line."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (if (not img)
        (insert (propertize (format "cannot load %s" url) 'face 'error))
      (insert-image img)
      ;; `insert-image' copies the spec, and the copy is what redisplay
      ;; animates: animate that one, not the object we were handed.
      (setq reddigg-ui--img-image
            (reddigg-ui--animate (get-text-property (point-min) 'display)
                                 (point-min))))
    (goto-char (point-min))))

(defun reddigg-ui--image-header (entry)
  "Header line text for the viewer, on ENTRY."
  (let* ((post (nth 1 entry))
         (title (or (and (hash-table-p post) (gethash "title" post)) ""))
         (size (if reddigg-ui--img-fit
                   (format "%d%%" (round (* 100 reddigg-ui--img-zoom)))
                 "natural"))
         (quality (cond (reddigg-ui--img-loading "preview, original loading")
                        (reddigg-ui--img-original "original")
                        ((nth 3 entry) "preview"))))
    (reddigg-ui--header
     (mapconcat #'identity
                (delq nil (list (truncate-string-to-width title 60 nil nil "…")
                                (format "%d/%d" (1+ reddigg-ui--img-index)
                                        (length reddigg-ui--img-entries))
                                size quality))
                " · ")
     (concat (reddigg-ui--hint "< > image" #'reddigg-ui-image-next) " · "
             (reddigg-ui--hint "f fit/natural" #'reddigg-ui-image-fit) " · "
             (reddigg-ui--hint "+/- zoom" #'reddigg-ui-image-zoom) " · "
             (reddigg-ui--hint (format "%s %s %s %s pan"
                                       (reddigg-ui--key #'reddigg-ui-image-pan-left "h")
                                       (reddigg-ui--key #'reddigg-ui-image-pan-right "n")
                                       (reddigg-ui--key #'reddigg-ui-image-pan-up "c")
                                       (reddigg-ui--key #'reddigg-ui-image-pan-down "t"))) " · "
             (reddigg-ui--hint (reddigg-ui--save-label) #'reddigg-ui-save-image) " · "
             (reddigg-ui--hint "w link" #'reddigg-ui-image-copy-post) " · "
             (reddigg-ui--hint "DEL back" #'reddigg-ui-image-back) " · "
             (reddigg-ui--hint "q quit" #'reddigg-ui-quit)))))

(defun reddigg-ui--image-entry () (nth reddigg-ui--img-index reddigg-ui--img-entries))

(defun reddigg-ui-image-next ()
  "Next image (wraps around)."
  (interactive)
  (setq reddigg-ui--img-index
        (mod (1+ reddigg-ui--img-index) (length reddigg-ui--img-entries)))
  (reddigg-ui--image-draw))

(defun reddigg-ui-image-prev ()
  "Previous image (wraps around)."
  (interactive)
  (setq reddigg-ui--img-index
        (mod (1- reddigg-ui--img-index) (length reddigg-ui--img-entries)))
  (reddigg-ui--image-draw))

(defun reddigg-ui--image-wants-original-p ()
  "Non-nil when the entry on screen has a larger version not yet asked for."
  (let ((entry (reddigg-ui--image-entry)))
    (and entry (nth 3 entry)
         (not (reddigg-ui--image-full-p (nth 0 entry))))))

(defun reddigg-ui--image-original-load ()
  "Fetch the current entry's original, swapping it in behind the preview.
The preview keeps the screen while the multi-megabyte file downloads,
and a failure keeps it for good and says so rather than leaving a hole."
  (let* ((entry (reddigg-ui--image-entry))
         (url (nth 0 entry))
         (orig (nth 3 entry))
         (buf (current-buffer))
         (gen reddigg-ui--img-gen))
    (unless orig (user-error "No larger version of this picture"))
    (puthash url t reddigg-ui--img-want)
    (setq reddigg-ui--img-loading t
          ;; Natural size: the original's own pixels, no caps.
          reddigg-ui--img-caps nil)
    (setq header-line-format (reddigg-ui--image-header entry))
    (reddigg-ui--load-image
     orig
     (lambda (img)
       (when (and (buffer-live-p buf)
                  (equal (buffer-local-value 'reddigg-ui--img-gen buf) gen))
         (with-current-buffer buf
           (setq reddigg-ui--img-loading nil)
           (cond
            ((null img)
             (remhash url reddigg-ui--img-want)
             (message "reddigg: cannot load the original, staying on the preview")
             (when (not reddigg-ui--img-fit)
               (setq reddigg-ui--img-fit t)
               (reddigg-ui--image-draw))
             (setq header-line-format (reddigg-ui--image-header entry)))
            ((not reddigg-ui--img-fit)
             ;; It arrived after all: the fit view is the original now.
             (setq reddigg-ui--img-original t)
             (reddigg-ui--image-draw))
            (t
             (setq reddigg-ui--img-url orig
                   reddigg-ui--img-original t)
             (setq header-line-format (reddigg-ui--image-header entry))
             (reddigg-ui--image-place img orig))))))
     nil nil t)))

(defun reddigg-ui-image-fit ()
  "Toggle between fitting the window and the image's own pixel size.
Natural size on a preview fetches the original first: the preview stays
on screen until it lands, so the switch shows the whole picture at once."
  (interactive)
  (setq reddigg-ui--img-fit (not reddigg-ui--img-fit)
        reddigg-ui--img-zoom 1.0)
  (if (and (not reddigg-ui--img-fit) (reddigg-ui--image-wants-original-p))
      (progn (reddigg-ui--image-original-load)
             (message "reddigg: natural size, loading the original..."))
    (reddigg-ui--image-draw)
    (message (if reddigg-ui--img-fit "reddigg: fit to window" "reddigg: natural size"))))

(defun reddigg-ui-image-reset ()
  "Back to fit, no zoom, top left corner."
  (interactive)
  (setq reddigg-ui--img-fit t
        reddigg-ui--img-zoom 1.0)
  (reddigg-ui--image-draw))

;; Panning is `image-mode''s own pixel-wise scrolling, on the keys
;; xah-fly-keys uses to move by line and character, so the picture moves
;; the way the cursor would.  That costs the viewer its n/p: n is pan
;; right now, and the arrows switch images instead.

(defun reddigg-ui--image-pan (dir)
  "Pan DIR (left, right, up, down): show more of that side of the picture.
A few columns or lines at a time, unlike `image-scroll-*' alone: a
whole screen loses the place you were looking at; a prefix does that
whole-screen jump instead."
  (let ((whole current-prefix-arg)
        (cols 8)
        (lines 4))
    ;; `image-forward-hscroll' and `image-next-line' take a negative
    ;; N to go the other way, and a bigger N means the view moves
    ;; towards the far edge: the picture itself slides the other way,
    ;; which is what panning looks like.
    (pcase dir
      ('left (if whole (image-scroll-right nil) (image-forward-hscroll (- cols))))
      ('right (if whole (image-scroll-left nil) (image-forward-hscroll cols)))
      ('up (if whole (image-scroll-down nil) (image-next-line (- lines))))
      ('down (if whole (image-scroll-up nil) (image-next-line lines))))))

(defun reddigg-ui-image-pan-left () "Pan the picture left." (interactive)
  (reddigg-ui--image-pan 'left))
(defun reddigg-ui-image-pan-right () "Pan the picture right." (interactive)
  (reddigg-ui--image-pan 'right))
(defun reddigg-ui-image-pan-up () "Pan the picture up." (interactive)
  (reddigg-ui--image-pan 'up))
(defun reddigg-ui-image-pan-down () "Pan the picture down." (interactive)
  (reddigg-ui--image-pan 'down))

(defun reddigg-ui-image-zoom (dir)
  "Zoom in (DIR 1) or out (DIR -1); a prefix asks instead."
  (interactive (list (if current-prefix-arg -1 1)))
  (let ((next (* reddigg-ui--img-zoom (if (> dir 0) 1.25 (/ 1.25)))))
    (when (or (> next 8) (< next 0.2))
      (user-error "Zoom stops at %s" (if (> dir 0) "800%" "20%")))
    (setq reddigg-ui--img-zoom next
          reddigg-ui--img-fit t)
    (reddigg-ui--image-draw)
    (message "%d%%" (round (* 100 next)))))

(defun reddigg-ui-image-gif ()
  "Play or pause an animated image."
  (interactive)
  (let ((img reddigg-ui--img-image))
    (unless (and img (image-multi-frame-p img))
      (user-error "Not an animated image"))
    (if-let* ((timer (image-animate-timer img)))
        (progn (cancel-timer timer) (message "reddigg: gif paused"))
      (reddigg-ui--animate img (point-min))
      (message "reddigg: gif playing"))))

(defun reddigg-ui-image-browse ()
  "Open the current image's post in the browser."
  (interactive)
  (let* ((entry (reddigg-ui--image-entry))
         (post (nth 1 entry)))
    (browse-url (if (and (hash-table-p post) (gethash "permalink" post))
                    (concat "https://www.reddit.com" (gethash "permalink" post))
                  (nth 0 entry)))))

(defun reddigg-ui-image-copy-post ()
  "Copy the reddit link of the post on screen.
The picture's own URL is `reddigg-ui-copy-media-link' on W: a viewer
entry can be a picture no post owns (an image linked in a comment), and
then that URL is all there is."
  (interactive)
  (let* ((entry (reddigg-ui--image-entry))
         (post (nth 1 entry))
         (path (and (hash-table-p post) (gethash "permalink" post)))
         (u (or (and path (concat "https://www.reddit.com" path))
                (nth 0 entry))))
    (kill-new u)
    (message "%s" u)))

(defun reddigg-ui-image-play ()
  "Play the current entry's post in mpv, when it has a video."
  (interactive)
  (let* ((post (nth 1 (reddigg-ui--image-entry)))
         (url (and (hash-table-p post) (reddigg-ui--video-url post))))
    (unless url (user-error "No video in this post"))
    (funcall reddigg-ui-player-function url)))

(defun reddigg-ui-image-back ()
  "Put the frame back where it was."
  (interactive)
  (let ((config reddigg-ui--img-restore)
        (pt reddigg-ui--img-point))
    (setq reddigg-ui--img-restore nil)
    (if (and config (ignore-errors (set-window-configuration config) t))
        (progn (when (and pt (marker-buffer pt) (eq (window-buffer) (marker-buffer pt)))
                 (goto-char (marker-position pt)))
               (set-buffer (window-buffer (selected-window))))
      (quit-window t))))

(defvar reddigg-ui-image-mode-map (make-sparse-keymap)
  "Keys of the image viewer.")

(define-key reddigg-ui-image-mode-map "q" #'reddigg-ui-quit)
(define-key reddigg-ui-image-mode-map (kbd "DEL") #'reddigg-ui-image-back)
(define-key reddigg-ui-image-mode-map (kbd "<right>") #'reddigg-ui-image-next)
(define-key reddigg-ui-image-mode-map (kbd "<left>") #'reddigg-ui-image-prev)
(define-key reddigg-ui-image-mode-map "h" #'reddigg-ui-image-pan-left)
(define-key reddigg-ui-image-mode-map "n" #'reddigg-ui-image-pan-right)
(define-key reddigg-ui-image-mode-map "c" #'reddigg-ui-image-pan-up)
(define-key reddigg-ui-image-mode-map "t" #'reddigg-ui-image-pan-down)
(define-key reddigg-ui-image-mode-map "f" #'reddigg-ui-image-fit)
(define-key reddigg-ui-image-mode-map "+" (lambda () (interactive) (reddigg-ui-image-zoom 1)))
(define-key reddigg-ui-image-mode-map "=" (lambda () (interactive) (reddigg-ui-image-zoom 1)))
(define-key reddigg-ui-image-mode-map "-" (lambda () (interactive) (reddigg-ui-image-zoom -1)))
(define-key reddigg-ui-image-mode-map "0" #'reddigg-ui-image-reset)
(define-key reddigg-ui-image-mode-map "g" #'reddigg-ui-image-gif)
(define-key reddigg-ui-image-mode-map "o" #'reddigg-ui-image-browse)
(define-key reddigg-ui-image-mode-map "w" #'reddigg-ui-image-copy-post)
(define-key reddigg-ui-image-mode-map "W" #'reddigg-ui-copy-media-link)
(define-key reddigg-ui-image-mode-map "s" #'reddigg-ui-save-image)
(define-key reddigg-ui-image-mode-map "V" #'reddigg-ui-save-video)
(define-key reddigg-ui-image-mode-map "u" #'reddigg-ui-user-at-point)
(define-key reddigg-ui-image-mode-map "v" #'reddigg-ui-image-play)
(define-key reddigg-ui-image-mode-map (kbd "<mouse-1>") #'reddigg-ui--mouse-open)

(define-derived-mode reddigg-ui-image-mode special-mode "reddigg-image"
  "Full-frame reddit image viewer."
  (setq-local truncate-lines nil
              cursor-type nil
              buffer-undo-list t
              mode-line-format nil
              reddigg-ui--img-fit t
              ;; Panning is `image-mode''s scrolling, and its window
              ;; bookkeeping starts out `t' meaning "not set up"; it
              ;; wants a list here (this mode is not `image-mode').
              image-mode-winprops-alist nil)
  (add-hook 'after-change-major-mode-hook #'reddigg-ui--apply-motion-keys nil t))

;;;; the peek pane
;;
;; i in a listing (or the frontpage) shows the row's image in a side
;; window without moving focus: the pane follows the listing's point,
;; n/p skip to the next row that has a picture, DEL closes it.  The pane
;; is a real Emacs window, so resizing the frame re-fits it, and
;; clicking it opens the full viewer.

(defvar-local reddigg-ui--peek-from nil "The listing the pane follows.")
(defvar-local reddigg-ui--peek-post nil "The post the pane shows.")
(defvar-local reddigg-ui--peek-url nil "The URL the pane shows.")
(defvar-local reddigg-ui--peek-gen 0 "Bumped per draw so a late fetch cannot paint.")

(defconst reddigg-ui--peek-buffer "*reddigg peek*")

(defun reddigg-ui--peek-window ()
  "The live peek window, or nil."
  (let ((buf (get-buffer reddigg-ui--peek-buffer)))
    (and buf (get-buffer-window buf t))))

(defun reddigg-ui--peek-draw (post url &optional from win)
  "Show URL, POST's image, in the pane, following FROM's rows.
FROM is only passed when the pane is (re)opened: the mode kills
buffer-local variables, so it must be set after the mode runs."
  (let ((buf (get-buffer-create reddigg-ui--peek-buffer)))
    (with-current-buffer buf
      (unless (derived-mode-p 'reddigg-ui-peek-mode) (reddigg-ui-peek-mode))
      (when from (setq reddigg-ui--peek-from from))
      (setq reddigg-ui--peek-post post
            reddigg-ui--peek-url url
            header-line-format (reddigg-ui--peek-header
                                post (length (reddigg-ui--post-image-urls post))))
      (let ((inhibit-read-only t)
            (gen (cl-incf reddigg-ui--peek-gen))
            (win (or win (get-buffer-window buf t))))
        (reddigg-ui--stop-animation (get-text-property (point-min) 'display))
        (erase-buffer)
        (insert (propertize "loading..." 'face 'reddigg-ui-meta))
        (when win
          (reddigg-ui--fetch-image
           url
           (lambda (img)
             (when (and (buffer-live-p buf)
                        (buffer-local-value 'reddigg-ui--peek-gen buf) gen)
               (with-current-buffer buf
                 (let ((inhibit-read-only t))
                   (erase-buffer)
                   (if img
                       (progn (insert-image img)
                              (reddigg-ui--animate
                               (get-text-property (point-min) 'display)
                               (point-min)))
                     (insert (propertize "cannot load" 'face 'error)))
                   (goto-char (point-min))))))
           :max-width (max 1 (round (* (window-body-width win t) 0.96)))
           :max-height (window-body-height win t)))))))

(defun reddigg-ui--peek-header (post total)
  "Header line for the pane showing POST, one of TOTAL images."
  (let ((title (or (and (hash-table-p post) (gethash "title" post)) "")))
    (reddigg-ui--header
     (format "%s%s"
             (truncate-string-to-width title 48 nil nil "…")
             (if (> total 1) (format " · %d images" total) ""))
     (concat (reddigg-ui--hint "RET view" #'reddigg-ui-peek-view) " · "
             (reddigg-ui--hint (reddigg-ui--save-label) #'reddigg-ui-save-image) " · "
             (reddigg-ui--hint "DEL close" #'reddigg-ui-peek-close) " · "
             (reddigg-ui--hint "q quit" #'reddigg-ui-quit)))))

(defun reddigg-ui-peek (&optional post)
  "Show the image of POST (default: the one at point) in a side pane."
  (interactive)
  (let* ((post (or post (reddigg-ui--current-post) (user-error "No post here")))
         (url (car (reddigg-ui--post-image-urls post))))
    (unless url (user-error "No image in this post"))
    (let ((buf (get-buffer-create reddigg-ui--peek-buffer))
          (from (current-buffer)))
      (unless (reddigg-ui--peek-window)
        (display-buffer buf '((display-buffer-in-side-window)
                              (side . right)
                              (slot . 0)
                              (window-width . 0.45)
                              (preserve-size . (t . t)))))
      (unless (reddigg-ui--peek-window)
        (user-error "Could not open a side window"))
      (reddigg-ui--peek-draw post url from))))

(defun reddigg-ui-peek-close ()
  "Close the side pane."
  (interactive)
  (let ((win (reddigg-ui--peek-window))
        (buf (get-buffer reddigg-ui--peek-buffer)))
    (when win (delete-window win))
    (when (buffer-live-p buf) (kill-buffer buf))))

(defun reddigg-ui-peek-view ()
  "Open the pane's image in the full viewer."
  (interactive)
  (unless (and reddigg-ui--peek-post reddigg-ui--peek-url)
    (user-error "Nothing in the pane"))
  (reddigg-ui--view-image reddigg-ui--peek-post reddigg-ui--peek-url))

(defun reddigg-ui--peek-state (var)
  "VAR as the pane's buffer holds it."
  (let ((buf (get-buffer reddigg-ui--peek-buffer)))
    (and buf (buffer-local-value var buf))))

(defun reddigg-ui--peek-follow ()
  "Point the pane at the image of the row at point.
Runs in the listing, which is why the pane's own state is read from its
buffer instead of from here."
  (when (reddigg-ui--peek-window)
    (let ((post (reddigg-ui--current-post))
          (shown (reddigg-ui--peek-state 'reddigg-ui--peek-post)))
      (when (and post (not (eq post shown)))
        (when-let* ((url (car (reddigg-ui--post-image-urls post))))
          (reddigg-ui--peek-draw post url))))))

(defun reddigg-ui--peek-follow-command ()
  "`post-command-hook' of a listing while the pane is open."
  (when (and (reddigg-ui--peek-window) (reddigg-ui--current-post))
    (reddigg-ui--peek-follow)))

(defvar reddigg-ui-peek-mode-map (make-sparse-keymap)
  "Keys of the peek pane.")

(define-key reddigg-ui-peek-mode-map "q" #'reddigg-ui-quit)
(define-key reddigg-ui-peek-mode-map (kbd "DEL") #'reddigg-ui-peek-close)
(define-key reddigg-ui-peek-mode-map (kbd "RET") #'reddigg-ui-peek-view)
(define-key reddigg-ui-peek-mode-map "I" #'reddigg-ui-peek-view)
(define-key reddigg-ui-peek-mode-map "w" #'reddigg-ui-copy-link)
(define-key reddigg-ui-peek-mode-map "W" #'reddigg-ui-copy-media-link)
(define-key reddigg-ui-peek-mode-map "s" #'reddigg-ui-save-image)
(define-key reddigg-ui-peek-mode-map "V" #'reddigg-ui-save-video)
(define-key reddigg-ui-peek-mode-map "u" #'reddigg-ui-user-at-point)
(define-key reddigg-ui-peek-mode-map (kbd "<mouse-1>") #'reddigg-ui-peek-view)
(define-key reddigg-ui-peek-mode-map "n" #'reddigg-ui-peek-next)
(define-key reddigg-ui-peek-mode-map "p" #'reddigg-ui-peek-prev)

(define-derived-mode reddigg-ui-peek-mode special-mode "reddigg-peek"
  "Side pane with the image of the row at point in a listing."
  (setq-local truncate-lines nil
              cursor-type nil
              buffer-undo-list t
              mode-line-format nil)
  (add-hook 'after-change-major-mode-hook #'reddigg-ui--apply-motion-keys nil t))

(defun reddigg-ui-peek-next () "Peek the next image of the listing." (interactive)
  (reddigg-ui--peek-step 1))
(defun reddigg-ui-peek-prev () "Peek the previous image of the listing." (interactive)
  (reddigg-ui--peek-step -1))

(defun reddigg-ui--peek-step (dir)
  "Move the source listing by one image in DIR and follow it."
  (let* ((from (reddigg-ui--peek-state 'reddigg-ui--peek-from))
         (src (and from (buffer-live-p from) from)))
    (if (not src)
        (user-error "No listing behind this pane")
      (let ((win (get-buffer-window src t)) (moved 0) done)
        (unless win (user-error "The listing is not on screen"))
        (with-selected-window win
          (with-current-buffer src
            (while (and (not done) (< moved 60))
              (let ((before (point)))
                (if (> dir 0) (reddigg-ui--row-next) (reddigg-ui--row-prev))
                (cl-incf moved)
                (when (eq before (point)) (setq moved 60))
                (when (let ((post (reddigg-ui--current-post)))
                        (and post (car (reddigg-ui--post-image-urls post))))
                  (setq done t))))
            (reddigg-ui--peek-follow)))
        (unless done (message "reddigg: no more images"))))))

(defun reddigg-ui--image-refit (&rest _)
  "Re-fit the viewer and the pane after their windows change size."
  (dolist (win (window-list nil 'no-minibuffer))
    (with-current-buffer (window-buffer win)
      (cond
       ((and (derived-mode-p 'reddigg-ui-image-mode) reddigg-ui--img-fit)
        ;; A frame move fires this with the same size: do not decode the
        ;; picture again for nothing.
        (let ((caps (reddigg-ui--image-caps win reddigg-ui--img-zoom
                                           reddigg-ui--img-fit)))
          (unless (equal caps reddigg-ui--img-caps)
            (reddigg-ui--image-draw win))))
       ((and (derived-mode-p 'reddigg-ui-peek-mode) reddigg-ui--peek-url)
        (reddigg-ui--peek-draw reddigg-ui--peek-post reddigg-ui--peek-url nil win))))))

(defvar reddigg-ui--refit-timer nil)

(defun reddigg-ui--on-size-change (frame)
  "Schedule a re-fit for FRAME's reddigg image windows."
  (when (seq-some (lambda (w)
                    (with-current-buffer (window-buffer w)
                      (or (and (derived-mode-p 'reddigg-ui-image-mode) reddigg-ui--img-fit)
                          (derived-mode-p 'reddigg-ui-peek-mode))))
                  (window-list frame 'no-minibuffer))
    (unless (and reddigg-ui--refit-timer (memq reddigg-ui--refit-timer timer-list))
      (setq reddigg-ui--refit-timer
            (run-with-idle-timer 0.25 nil
                                 (lambda ()
                                   (setq reddigg-ui--refit-timer nil)
                                   (reddigg-ui--image-refit)))))))

(add-hook 'window-size-change-functions #'reddigg-ui--on-size-change)

;;;; post page
;;
;; One buffer, reused: it knows the listing it came from and where in it
;; the post is, so n/p walk the listing without going back, and q puts
;; the frame back the way it was.

(defvar reddigg-ui--post-buffer "*reddigg: post*")

;;;###autoload
(defun reddigg-ui-post (path &optional post-from)
  "Open the post at reddit PATH (a permalink or URL).
POST-FROM, when given, is the listing to walk with n/p."
  (interactive (list (read-string "Post URL or path: ")))
  (let ((path (concat "/" (reddigg--normalize-cmt-path path) "/")))
    (reddigg-ui--show-post path post-from nil)))

(defun reddigg-ui--open-post (post listing)
  "Open POST from LISTING, full frame, and remember where it sits."
  (let ((index (and listing
                    (with-current-buffer listing
                      (seq-position reddigg-ui--posts post
                                    (lambda (a b) (equal (gethash "id" a)
                                                         (gethash "id" b))))))))
    (reddigg-ui--show-post (concat "/" (reddigg--normalize-cmt-path
                                        (gethash "permalink" post)) "/")
                           listing index)))

(defun reddigg-ui--show-post (path listing index)
  "Show the post at PATH; LISTING and INDEX let n/p walk it."
  (reddigg-ui--note-entry)
  (let* ((buf (get-buffer-create reddigg-ui--post-buffer))
         (config (or (and (eq (window-buffer) buf)
                          (buffer-local-value 'reddigg-ui--restore buf))
                     (current-window-configuration))))
    (with-current-buffer buf
      (unless (derived-mode-p 'reddigg-ui-post-mode) (reddigg-ui-post-mode))
      (setq reddigg-ui--from listing
            reddigg-ui--index index
            reddigg-ui--path path
            ;; The page is empty now: keys must not act on the post that
            ;; was here before (its image, its comments, its counter).
            reddigg-ui--post nil
            reddigg-ui--prior nil
            reddigg-ui--gal-urls nil
            reddigg-ui--gal-index 0
            reddigg-ui--gal-cell nil
            reddigg-ui--gal-counter nil
            header-line-format
            (reddigg-ui--header
             (or (and listing (buffer-live-p listing)
                      (format "%s · post %s"
                              (if (eq (buffer-local-value 'reddigg-ui--sub listing) :front)
                                  "frontpage"
                                (format "r/%s" (buffer-local-value 'reddigg-ui--sub listing)))
                              (if index (1+ index) "?")))
                 "reddigg")
             (concat (reddigg-ui--hint "DEL back" #'reddigg-ui-back) " · "
                     (reddigg-ui--hint "q quit" #'reddigg-ui-quit))))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize "loading..." 'face 'reddigg-ui-meta))))
    (reddigg-ui--select-page-window)
    (switch-to-buffer buf)
    (delete-other-windows)
    (with-current-buffer buf (setq reddigg-ui--restore config))
    (reddigg-ui--load-post buf)))

(defun reddigg-ui-walk-next () (interactive) (reddigg-ui--walk 1))
(defun reddigg-ui-walk-prev () (interactive) (reddigg-ui--walk -1))

(defun reddigg-ui--walk (dir)
  "Open the next (DIR 1) or previous post of the listing."
  (if (not (and reddigg-ui--from (buffer-live-p reddigg-ui--from) reddigg-ui--index))
      (message "no listing to walk here (%s)"
               (if dir "n" "p"))
    (let* ((posts (buffer-local-value 'reddigg-ui--posts reddigg-ui--from))
           (i (+ reddigg-ui--index dir)))
      (if (or (< i 0) (>= i (length posts)))
          (message (if dir "last post" "first post"))
        (let ((post (nth i posts)))
          ;; The listing follows along: its point sits on the row we read.
          (with-current-buffer reddigg-ui--from
            (reddigg-ui--goto-post-row (gethash "id" post)))
          (reddigg-ui--show-post
           (concat "/" (reddigg--normalize-cmt-path (gethash "permalink" post)) "/")
           reddigg-ui--from i))))))

(defun reddigg-ui--load-post (buf)
  (with-current-buffer buf
    (reddigg-ui--get
     (concat (string-remove-suffix "/" reddigg-ui--path) ".json?raw_json=1&limit=500")
     (lambda (res)
       (when (buffer-live-p buf)
         (with-current-buffer buf (reddigg-ui--render-post res))))
     (lambda (m) (message "reddigg: %s" m)))))

(defun reddigg-ui--bar (depth)
  "Line prefix for DEPTH."
  (let ((faces '(reddigg-ui-bar-1 reddigg-ui-bar-2 reddigg-ui-bar-3 reddigg-ui-bar-4))
        (s ""))
    (dotimes (i depth)
      (setq s (concat s (propertize "│ " 'face (nth (% i 4) faces)))))
    s))

;;;; the post's image (and its gallery)
;;
;; The post page shows one image, the first of a gallery, at the width
;; of the window and never taller than `reddigg-ui-image-max-height' of
;; it; a counter line under it says which of how many, and [ ] turn the
;; page through the rest without leaving the post.  RET on the image (or
;; on its counter) opens the full viewer there.

(defun reddigg-ui--post-image-caps ()
  "Pixel caps (WIDTH . HEIGHT) for the post's image in this window."
  (let ((win (or (get-buffer-window (current-buffer) t) (selected-window))))
    (cons (max 320 (window-body-width win t))
          (max 240 (round (* reddigg-ui-image-max-height
                             (window-body-height win t)))))))

(defun reddigg-ui--gallery-label ()
  "Text of the counter line under the post's image."
  (let ((n (length reddigg-ui--gal-urls)))
    (if (> n 1)
        (format "%d/%d · RET view · [ ] cycle" (1+ reddigg-ui--gal-index) n)
      "RET view")))

(defun reddigg-ui--image-props ()
  "Text properties making an image (or its counter) open the viewer."
  (list 'reddigg-ui-image t 'mouse-face 'highlight
        'help-echo "RET view · i peek"))

(defun reddigg-ui--insert-post-image (post)
  "Insert POST's first image and its counter line at point."
  (setq reddigg-ui--gal-urls (reddigg-ui--post-image-urls post)
        reddigg-ui--gal-index 0
        reddigg-ui--gal-cell nil
        reddigg-ui--gal-counter nil)
  (when reddigg-ui--gal-urls
    (let* ((cell (reddigg-ui--insert-cell 1 1 0))
           (beg (plist-get cell :beg))
           (caps (reddigg-ui--post-image-caps)))
      (setq reddigg-ui--gal-cell cell)
      (add-text-properties beg (1+ beg) (reddigg-ui--image-props))
      (reddigg-ui--show-image-in-cell cell (nth 0 reddigg-ui--gal-urls) 1 t
                                      :max-width (car caps) :max-height (cdr caps))
      (insert "\n")
      (let ((b (point)))
        (insert (apply #'propertize (reddigg-ui--gallery-label)
                       'face 'reddigg-ui-media (reddigg-ui--image-props)))
        (setq reddigg-ui--gal-counter (copy-marker b)))
      (insert "\n")
      ;; The rest of a gallery is already being fetched as you look.
      (when-let* ((next (nth 1 reddigg-ui--gal-urls)))
        (reddigg-ui--prefetch next)))))

(defun reddigg-ui--show-gallery ()
  "Show the current gallery image and refresh the counter line."
  (when (and reddigg-ui--gal-cell reddigg-ui--gal-urls)
    (let ((caps (reddigg-ui--post-image-caps)))
      (reddigg-ui--show-image-in-cell reddigg-ui--gal-cell
                                      (nth reddigg-ui--gal-index reddigg-ui--gal-urls)
                                      1 t :max-width (car caps) :max-height (cdr caps))
      (when-let* ((n (length reddigg-ui--gal-urls))
                  (next (nth (mod (1+ reddigg-ui--gal-index) n)
                             reddigg-ui--gal-urls)))
        (reddigg-ui--prefetch next)))
    (when (and reddigg-ui--gal-counter (marker-buffer reddigg-ui--gal-counter))
      (let ((inhibit-read-only t))
        (save-excursion
          (goto-char reddigg-ui--gal-counter)
          (delete-region (point) (line-end-position))
          (insert (apply #'propertize (reddigg-ui--gallery-label)
                         'face 'reddigg-ui-media (reddigg-ui--image-props))))))))

(defun reddigg-ui--gallery-step (dir)
  "Show the next (DIR 1) or previous (DIR -1) image of the gallery."
  (unless reddigg-ui--gal-urls (user-error "No image in this post"))
  (unless (> (length reddigg-ui--gal-urls) 1) (user-error "No gallery in this post"))
  (setq reddigg-ui--gal-index
        (mod (+ reddigg-ui--gal-index dir) (length reddigg-ui--gal-urls)))
  (reddigg-ui--show-gallery))

(defun reddigg-ui-gallery-next () "Next image of a gallery post." (interactive)
  (reddigg-ui--gallery-step 1))
(defun reddigg-ui-gallery-prev () "Previous image of a gallery post." (interactive)
  (reddigg-ui--gallery-step -1))

(defun reddigg-ui--post-header (post)
  "Header line for POST, with the walk position when there is one."
  (reddigg-ui--header
   (format "%s · %s pts · %s comments%s"
           (propertize (format "r/%s" (gethash "subreddit" post)) 'face 'reddigg-ui-sub)
           (reddigg-ui--num (gethash "score" post))
           (reddigg-ui--num (gethash "num_comments" post))
           (if (and reddigg-ui--from reddigg-ui--index)
               (format " · post %d/%d" (1+ reddigg-ui--index)
                       (length (buffer-local-value 'reddigg-ui--posts reddigg-ui--from)))
             ""))
   (concat (reddigg-ui--hint "n/p posts" #'reddigg-ui-walk-next) " · "
           (reddigg-ui--hint "[ ] image" #'reddigg-ui-gallery-next) " · "
           (reddigg-ui--hint "I view" #'reddigg-ui-view-image) " · "
           (reddigg-ui--hint (reddigg-ui--save-label) #'reddigg-ui-save-image) " · "
           (reddigg-ui--hint "DEL back" #'reddigg-ui-back) " · "
           (reddigg-ui--hint "q quit" #'reddigg-ui-quit))))

(defun reddigg-ui--render-post (res)
  (let* ((post (gethash "data" (reddigg-ui--get-in res 0 "data" "children" 0)))
         (pid (gethash "id" post))
         (inhibit-read-only t))
    (setq reddigg-ui--post post
          reddigg-ui--prior (reddigg-ui--seen-p pid)
          reddigg-ui--new-ids (list pid)
          header-line-format (reddigg-ui--post-header post))
    (erase-buffer)
    (insert (propertize (gethash "title" post)
                        'face '(:inherit reddigg-ui-title :height 1.25)) "\n")
    (insert (reddigg-ui--author-button (or (gethash "author" post) "[deleted]"))
            (propertize (format "  %s pts  %s  %s comments"
                                (reddigg-ui--num (gethash "score" post))
                                (reddigg-ui--age (gethash "created_utc" post))
                                (reddigg-ui--num (gethash "num_comments" post)))
                        'face 'reddigg-ui-meta)
            (let ((flair (gethash "link_flair_text" post)))
              (if (and flair (not (string-empty-p flair)))
                  (propertize (format "  [%s]" flair) 'face 'reddigg-ui-meta) ""))
            "\n")
    (let ((u (gethash "url" post)))
      (unless (or (eq (gethash "is_self" post) t) (reddigg-ui--image-url-p u))
        (insert (propertize u 'face 'link) "\n")))
    (let ((tag (reddigg-ui--media-tag post)))
      (when (and tag (reddigg-ui--video-url post))
        (insert (propertize (format "  [%s]  v to play" tag) 'face 'reddigg-ui-media) "\n")))
    (reddigg-ui--insert-post-image post)
    (let ((text (gethash "selftext" post)))
      (when (and (stringp text) (not (string-empty-p text)))
        (insert "\n" (reddigg-ui--format-body text) "\n")))
    (insert (propertize (format "COMMENTS %s\n" (reddigg-ui--num (gethash "num_comments" post)))
                        'face 'reddigg-ui-header-dim))
    (let ((cmts (reddigg-ui--get-in res 1 "data" "children")))
      (reddigg-ui--insert-comments (reddigg-ui--list cmts) 0))
    (reddigg-ui--mark-seen reddigg-ui--new-ids)
    (goto-char (point-min))
    (message "")))

(defun reddigg-ui--insert-comments (things depth)
  "Insert THINGS (comment/more hash tables) at point, at DEPTH."
  (dolist (th things)
    (let ((kind (gethash "kind" th))
          (data (gethash "data" th)))
      (cond
       ((equal kind "more")
        (reddigg-ui--insert-more data depth))
       ((hash-table-p data)
        (reddigg-ui--insert-comment data depth)
        (let ((replies (gethash "replies" data)))
          (when (hash-table-p replies)
            (reddigg-ui--insert-comments
             (reddigg-ui--list (reddigg-ui--get-in replies "data" "children"))
             (1+ depth)))))))))

(defun reddigg-ui--insert-comment (data depth)
  (let* ((id (gethash "id" data))
         (seen (reddigg-ui--seen-p id))
         (new (and reddigg-ui--prior (not seen)))
         (prefix (reddigg-ui--bar depth))
         (b (point))
         (score (gethash "score" data))
         (mine (equal (gethash "author" data) (gethash "author" reddigg-ui--post))))
    (push id reddigg-ui--new-ids)
    (insert (if new (propertize "● " 'face 'reddigg-ui-new) "")
            (reddigg-ui--author-button
             (or (gethash "author" data) "[deleted]")
             (if mine '(:inherit reddigg-ui-author :weight bold) 'reddigg-ui-author))
            (propertize (format "  %s  %s"
                                (if (numberp score)
                                    (format "%s pts" (reddigg-ui--num score))
                                  "[score hidden]")
                                (reddigg-ui--age (gethash "created_utc" data)))
                        'face 'reddigg-ui-meta))
    (add-text-properties b (point) (list 'line-prefix prefix 'wrap-prefix prefix))
    (reddigg-ui--mark-item b (point) 'reddigg-ui-cid id 'reddigg-ui-depth depth
                           'reddigg-ui-cdata data)
    (let ((bb (point)))
      (insert "\n" (reddigg-ui--format-body (or (gethash "body" data) "")) "\n")
      (add-text-properties (1+ bb) (point) (list 'line-prefix prefix 'wrap-prefix prefix))
      (when (and seen (not new))
        (add-face-text-property b (point) 'reddigg-ui-seen t)))))

(defun reddigg-ui--insert-more (data depth)
  (let* ((ids (reddigg-ui--list (gethash "children" data)))
         (prefix (reddigg-ui--bar depth))
         (b (point))
         (count (or (gethash "count" data) (length ids))))
    (insert (propertize (if ids (format "[+%d more replies]" count) "[continue this thread]")
                        'face 'reddigg-ui-media))
    (add-text-properties b (point) (list 'line-prefix prefix 'wrap-prefix prefix))
    (reddigg-ui--mark-item b (point) 'reddigg-ui-depth depth
                           'reddigg-ui-more (or ids t)
                           'reddigg-ui-parent (gethash "parent_id" data))
    (insert "\n")))

;;;; folding

(defun reddigg-ui--cmt-header ()
  "Start of the comment header at or above point, or nil."
  (save-excursion
    (beginning-of-line)
    (while (and (not (bobp)) (not (get-text-property (point) 'reddigg-ui-cid)))
      (forward-line -1))
    (and (get-text-property (point) 'reddigg-ui-cid) (point))))

(defun reddigg-ui--subtree-end (start depth)
  "End of the comments below START above DEPTH, and how many."
  (let ((pos (line-end-position)) (n 0) (end nil))
    (save-excursion
      (goto-char start)
      (while (and (not end)
                  (setq pos (next-single-property-change pos 'reddigg-ui-depth nil (point-max))))
        (let ((d (get-text-property pos 'reddigg-ui-depth)))
          (cond ((>= pos (point-max)) (setq end (point-max)))
                ((and d (<= d depth)) (setq end pos))
                (d (cl-incf n)))))
      (cons (or end (point-max)) n))))

(defun reddigg-ui--fold-overlay (eol)
  (seq-find (lambda (o) (overlay-get o 'reddigg-ui-fold)) (overlays-in eol (1+ eol))))

(defun reddigg-ui--fold-at (hdr)
  "Toggle the fold of the comment whose header starts at HDR."
  (save-excursion
    (goto-char hdr)
    (let* ((eol (line-end-position))
           (ov (reddigg-ui--fold-overlay eol)))
      (if ov (delete-overlay ov)
        (let* ((depth (get-text-property hdr 'reddigg-ui-depth))
               (r (reddigg-ui--subtree-end hdr depth))
               (end (1- (car r))))
          (when (> end eol)
            (let ((o (make-overlay eol end)))
              (overlay-put o 'reddigg-ui-fold t)
              (overlay-put o 'display
                           (propertize (if (> (cdr r) 0)
                                           (format " [+%d replies]" (cdr r))
                                         " [...]")
                                       'face 'reddigg-ui-media))
              (overlay-put o 'evaporate t))))))))

(defun reddigg-ui-fold ()
  "Fold or unfold the comment at point and its replies."
  (interactive)
  (let ((hdr (reddigg-ui--cmt-header)))
    (if hdr
        (progn (reddigg-ui--fold-at hdr) (goto-char hdr))
      (user-error "Not on a comment"))))

(defun reddigg-ui-fold-all ()
  "Unfold everything, or fold every top-level comment."
  (interactive)
  (let ((ovs (seq-filter (lambda (o) (overlay-get o 'reddigg-ui-fold))
                         (overlays-in (point-min) (point-max)))))
    (if ovs (mapc #'delete-overlay ovs)
      (save-excursion
        (goto-char (point-min))
        (let (p)
          (while (setq p (reddigg-ui--next-start (point)))
            (goto-char p)
            (when (and (get-text-property p 'reddigg-ui-cid)
                       (eql (get-text-property p 'reddigg-ui-depth) 0))
              (reddigg-ui--fold-at p))
            (goto-char (min (point-max) (1+ (line-end-position))))))))))

;;;; RET in a post

(defun reddigg-ui--image-at-point-p ()
  "Non-nil when point is on a post image or its counter line."
  (and (get-text-property (point) 'reddigg-ui-image) t))

(defun reddigg-ui--picture-at-point ()
  "The (POST . URL) picture at point, or (POST . nil).
An image URL at point wins over the post's own picture; the post's
image cell and its counter mean the gallery image on show.  A link that
is not an image gives no URL even when the post has a picture, because
I must not go and show another one than the one you pointed at."
  (let* ((post (reddigg-ui--current-post))
         (url (thing-at-point 'url t)))
    (cond
     ((reddigg-ui--image-at-point-p)
      (cons post (or (and (derived-mode-p 'reddigg-ui-post-mode)
                          (nth reddigg-ui--gal-index reddigg-ui--gal-urls))
                     (car (reddigg-ui--post-image-urls post)))))
     ((and url (reddigg-ui--image-url-p url)) (cons post url))
     ((null url) (cons post (car (reddigg-ui--post-image-urls post))))
     (t (cons post nil)))))

(defun reddigg-ui-view-image ()
  "Open the picture here in the viewer.
An image URL at point wins: that picture, with the post's other
pictures after it.  On the post's image or its counter it is the
gallery image being shown.  Anywhere else it is the picture of the post
(or listing row) at point, so I works from any line of any reddigg
buffer.  A link that is not an image is refused: RET opens it, v plays
it."
  (interactive)
  (cond
   ((derived-mode-p 'reddigg-ui-peek-mode) (reddigg-ui-peek-view))
   (t
    (let* ((here (reddigg-ui--picture-at-point))
           (post (car here))
           (picture (cdr here))
           (url (thing-at-point 'url t)))
      (cond
       (picture (reddigg-ui--view-image post picture))
       ((and url (not (reddigg-ui--image-url-p url)))
        (user-error "%s is not an image (RET opens it, v plays video)"
                    (truncate-string-to-width url 40 nil nil "…")))
       ((null post) (user-error "No post here"))
       (t (user-error "No image in this post")))))))

(defun reddigg-ui-peek-image ()
  "Peek this row's image in a side pane; in a post, view it instead.
The post page already shows its image, so there the pane would only
repeat it."
  (interactive)
  (if (derived-mode-p 'reddigg-ui-post-mode)
      (reddigg-ui-view-image)
    (reddigg-ui-peek)))

(defun reddigg-ui-post-ret ()
  "View the image at point, follow a link, load more replies, or fold."
  (interactive)
  (let ((url (thing-at-point 'url t))
        (more (get-text-property (point) 'reddigg-ui-more)))
    (cond ((reddigg-ui--image-at-point-p) (reddigg-ui-view-image))
          (more (reddigg-ui--load-more))
          (url (if (reddigg-ui--image-url-p url)
                   (reddigg-ui--view-image reddigg-ui--post url)
                 (browse-url url)))
          ((reddigg-ui--cmt-header) (reddigg-ui-fold))
          (t (user-error "Nothing here")))))

(defun reddigg-ui--load-more ()
  (let* ((more (get-text-property (point) 'reddigg-ui-more))
         (depth (get-text-property (point) 'reddigg-ui-depth))
         (parent (get-text-property (point) 'reddigg-ui-parent))
         (buf (current-buffer))
         (start (reddigg-ui--item-start)))
    (if (eq more t)
        ;; "continue this thread": that comment as its own page
        (let ((cid (string-remove-prefix "t1_" parent)))
          (reddigg-ui--show-post (format "%s%s/" reddigg-ui--path cid)
                                 reddigg-ui--from reddigg-ui--index))
      (let* ((batch (seq-take more 100))
             (rest (seq-drop more 100))
             (path (concat (format reddigg--cmt-more-path
                                   (gethash "name" reddigg-ui--post)
                                   (string-join batch ","))
                           "&raw_json=1")))
        (message "reddigg: loading replies...")
        (reddigg-ui--get
         path
         (lambda (res)
           (when (buffer-live-p buf)
             (with-current-buffer buf
               (let* ((things (reddigg--nest-things
                               (mapcar #'reddigg--normalize-thing
                                       (reddigg-ui--list
                                        (reddigg-ui--get-in res "json" "data" "things")))))
                      (inhibit-read-only t)
                      (end (save-excursion (goto-char start) (forward-line 1) (point))))
                 (setq reddigg-ui--new-ids nil)
                 (goto-char start)
                 (delete-region start end)
                 (save-excursion
                   (reddigg-ui--insert-comments things depth)
                   (when rest
                     (let ((h (make-hash-table :test 'equal)))
                       (puthash "children" (vconcat rest) h)
                       (puthash "count" (length rest) h)
                       (reddigg-ui--insert-more h depth))))
                 (reddigg-ui--mark-seen reddigg-ui--new-ids)
                 (message "reddigg: %d replies" (length things))))))
         (lambda (m) (message "reddigg: could not load replies: %s" m)))))))

;;;; reload / entry

(defun reddigg-ui-reload ()
  "Reload this page."
  (interactive)
  (cond ((derived-mode-p 'reddigg-ui-home-mode) (reddigg-ui-home t))
        ((derived-mode-p 'reddigg-ui-list-mode)
         (setq reddigg-ui--posts nil reddigg-ui--after nil)
         (reddigg-ui--load-posts (current-buffer)))
        ((derived-mode-p 'reddigg-ui-post-mode)
         (reddigg-ui--load-post (current-buffer)))))

;;;###autoload
(defalias 'reddigg-ui 'reddigg-ui-home)

(provide 'reddigg-ui)
;;; reddigg-ui.el ends here
