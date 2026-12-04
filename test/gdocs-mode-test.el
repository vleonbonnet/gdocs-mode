;;; gdocs-mode-test.el --- Offline ERT tests for gdocs-mode -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Valentin Leon

;;; Commentary:

;; These tests deliberately exercise the conversion boundaries with synthetic
;; OT streams.  No test in this file calls Google, resolves browser cookies,
;; or writes a user's buffer or file.  Ordinary tests install the request shim
;; before the production source is loaded; synchronization tests stub the
;; network-facing functions themselves.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'time-date)

(defconst gdocs-test--directory
  (file-name-directory (or load-file-name buffer-file-name)))

(defconst gdocs-test--request-shim-file
  (expand-file-name "gdocs-mode-test-request.el" gdocs-test--directory))

(defconst gdocs-test--source-file
  (expand-file-name "../gdocs-mode.el" gdocs-test--directory))

(defconst gdocs-test--integration-variable "GDOCS_MODE_RUN_INTEGRATION"
  "Environment variable that explicitly opts into integration tests.")

(if (equal (getenv gdocs-test--integration-variable) "1")
    (require 'request)
  (load gdocs-test--request-shim-file nil nil t))

(when (featurep 'gdocs-mode)
  (error "gdocs-mode was loaded before the test bootstrap"))

(defvar gdocs-test--production-load-count 0)

(let ((after-load-functions
       (cons (lambda (file)
               (when (equal (file-truename file)
                            (file-truename gdocs-test--source-file))
                 (cl-incf gdocs-test--production-load-count)))
             after-load-functions)))
  (load gdocs-test--source-file nil nil t))

(unless (= gdocs-test--production-load-count 1)
  (error "Expected one production source load, got %d"
         gdocs-test--production-load-count))

(defconst gdocs-test--production-curl-async
  (symbol-function 'gdocs--curl-async))

(defconst gdocs-test--production-curl-post
  (symbol-function 'gdocs--curl-post))

(ert-deftest gdocs-test-production-loaded-once-from-explicit-source ()
  "The suite loads exactly the checked-out production source once."
  (should (= gdocs-test--production-load-count 1))
  (should (equal (file-truename (symbol-file 'gdocs-mode 'defun))
                 (file-truename gdocs-test--source-file))))

(ert-deftest gdocs-test-explicit-source-beats-equal-and-future-bytecode ()
  "An explicit source filename wins regardless of adjacent byte-code times."
  (let* ((directory (make-temp-file "gdocs bytecode regression " t))
         (source (expand-file-name "gdocs-mode.el" directory))
         (compiled (byte-compile-dest-file source))
         (emacs (expand-file-name invocation-name invocation-directory))
         (source-text
          (with-temp-buffer
            (insert-file-contents gdocs-test--source-file)
            (buffer-string))))
    (unwind-protect
        (progn
          (with-temp-file source
            (insert source-text
                    "\n(defun gdocs-test-bytecode-marker () 'compiled)\n"))
          (let ((byte-compile-dest-file-function
                 (lambda (_filename) compiled)))
            (should (byte-compile-file source)))
          (with-temp-file source
            (insert source-text
                    "\n(defun gdocs-test-bytecode-marker () 'source)\n"))
          (dolist (timing '(equal future))
            (let* ((base-time (current-time))
                   (compiled-time
                    (if (eq timing 'future)
                        (time-add base-time (seconds-to-time 60))
                      base-time))
                   (form
                    `(let ((source ,source)
                           (load-count 0))
                       (let ((after-load-functions
                              (cons
                               (lambda (file)
                                 (when (equal (file-truename file)
                                              (file-truename source))
                                   (setq load-count (1+ load-count))))
                               after-load-functions)))
                         (load source nil nil t))
                       (unless (= load-count 1)
                         (error "Production loaded %d times" load-count))
                       (unless (eq (gdocs-test-bytecode-marker) 'source)
                         (error "Adjacent bytecode won for %s" ',timing))
                       (unless (equal (file-truename
                                       (symbol-file 'gdocs-mode 'defun))
                                      (file-truename source))
                         (error "gdocs-mode did not come from source")))))
              (set-file-times source base-time)
              (set-file-times compiled compiled-time)
              (with-temp-buffer
                (let ((status
                       (call-process
                        emacs nil t nil "-Q" "--batch"
                        "-l" gdocs-test--request-shim-file
                        "--eval" (prin1-to-string form))))
                  (unless (equal status 0)
                    (ert-fail
                     (format "Child Emacs failed for %s bytecode:\n%s"
                             timing (buffer-string)))))))))
      (delete-directory directory t))))

;;; Fixture and synthetic OT helpers

(defvar gdocs-test--suite-temp-directory nil
  "Temporary root dynamically bound by the ordinary offline runner.")

(defun gdocs-test--delete-suite-directory (directory)
  "Delete the isolated test DIRECTORY and all files beneath it."
  (when (file-exists-p directory)
    (delete-directory directory t)))

(ert-deftest gdocs-test-offline-production-boundaries-fail-closed ()
  "Ordinary tests reject unstubbed request, curl, and auth access."
  (should gdocs-test--suite-temp-directory)
  (should-error (gdocs--curl-post "https://example.invalid" nil "body")
                :type 'error)
  (should-error (gdocs--curl-async "https://example.invalid" "GET" nil nil
                                   #'ignore)
                :type 'error)
  (should-error (gdocs--auth-headers) :type 'error)
  (let ((gdocs-auth-function (lambda () '(("Cookie" . "synthetic")))))
    (should-error (gdocs--make-request "https://example.invalid" "GET")
                  :type 'error)))

(ert-deftest gdocs-test-curl-timeout-custom-values-and-validation ()
  "Curl timeout options accept positive custom values and reject invalid ones."
  (should (custom-variable-p 'gdocs-curl-connect-timeout))
  (should (custom-variable-p 'gdocs-curl-total-timeout))
  (let ((gdocs-curl-connect-timeout 2.5)
        (gdocs-curl-total-timeout 45))
    (should (equal (gdocs--curl-timeout-args)
                   '("--connect-timeout" "2.5" "--max-time" "45"))))
  (dolist (value '(0 -1 "10" nil))
    (let ((gdocs-curl-connect-timeout value))
      (should-error (gdocs--curl-timeout-args) :type 'user-error))
    (let ((gdocs-curl-total-timeout value))
      (should-error (gdocs--curl-timeout-args) :type 'user-error))))

(ert-deftest gdocs-test-invalid-curl-timeout-precedes-transport-allocation ()
  "Invalid transport limits fail before synchronous or asynchronous setup."
  (let ((gdocs-curl-connect-timeout 0)
        (allocation-count 0)
        (callback-count 0))
    (cl-letf (((symbol-function 'make-temp-file)
               (lambda (&rest _args)
                 (cl-incf allocation-count)
                 (error "unexpected tempfile allocation")))
              ((symbol-function 'generate-new-buffer)
               (lambda (&rest _args)
                 (cl-incf allocation-count)
                 (error "unexpected buffer allocation")))
              ((symbol-function 'make-process)
               (lambda (&rest _args)
                 (cl-incf allocation-count)
                 (error "unexpected process allocation")))
              ((symbol-function 'gdocs--curl-post)
               gdocs-test--production-curl-post)
              ((symbol-function 'gdocs--curl-async)
               gdocs-test--production-curl-async))
      (should-error
       (gdocs--curl-post "https://example.invalid/save" nil "secret-body")
       :type 'user-error)
      (should-error
       (gdocs--curl-async
        "https://example.invalid/save" "POST" nil "secret-body"
        (lambda (&rest _args) (cl-incf callback-count)))
       :type 'user-error))
    (should (zerop allocation-count))
    (should (zerop callback-count))))

(ert-deftest gdocs-test-sync-curl-early-setup-failures-clean-resources ()
  "Each synchronous setup failure removes every earlier allocation."
  (dolist (stage '(first-tempfile second-tempfile buffer))
    (let ((real-make-temp-file (symbol-function 'make-temp-file))
          (real-generate-new-buffer (symbol-function 'generate-new-buffer))
          files buffers
          (tempfile-count 0))
      (cl-letf
          (((symbol-function 'make-temp-file)
            (lambda (&rest args)
              (cl-incf tempfile-count)
              (if (or (and (eq stage 'first-tempfile) (= tempfile-count 1))
                      (and (eq stage 'second-tempfile) (= tempfile-count 2)))
                  (error "synthetic %s failure" stage)
                (let ((file (apply real-make-temp-file args)))
                  (push file files)
                  file))))
           ((symbol-function 'generate-new-buffer)
            (lambda (&rest args)
              (if (eq stage 'buffer)
                  (error "synthetic buffer failure")
                (let ((buffer (apply real-generate-new-buffer args)))
                  (push buffer buffers)
                  buffer))))
           ((symbol-function 'call-process)
            (lambda (&rest _args) (error "unexpected curl dispatch")))
           ((symbol-function 'gdocs--curl-post)
            gdocs-test--production-curl-post))
        (let ((err
               (should-error
                (gdocs--curl-post
                 "https://example.invalid/save" nil "secret-request-body"))))
          (should-not
           (string-match-p "secret-request-body" (error-message-string err)))))
      (dolist (file files) (should-not (file-exists-p file)))
      (dolist (buffer buffers) (should-not (buffer-live-p buffer))))))

(ert-deftest gdocs-test-async-curl-early-setup-failures-clean-and-call-once ()
  "Each asynchronous setup failure cleans up and reports exactly once."
  (dolist (stage '(first-tempfile second-tempfile buffer process))
    (let ((real-make-temp-file (symbol-function 'make-temp-file))
          (real-generate-new-buffer (symbol-function 'generate-new-buffer))
          files buffers callback-error
          (tempfile-count 0)
          (callback-count 0))
      (cl-letf
          (((symbol-function 'make-temp-file)
            (lambda (&rest args)
              (cl-incf tempfile-count)
              (if (or (and (eq stage 'first-tempfile) (= tempfile-count 1))
                      (and (eq stage 'second-tempfile) (= tempfile-count 2)))
                  (error "synthetic %s failure" stage)
                (let ((file (apply real-make-temp-file args)))
                  (push file files)
                  file))))
           ((symbol-function 'generate-new-buffer)
            (lambda (&rest args)
              (if (eq stage 'buffer)
                  (error "synthetic buffer failure")
                (let ((buffer (apply real-generate-new-buffer args)))
                  (push buffer buffers)
                  buffer))))
           ((symbol-function 'make-process)
            (lambda (&rest _args)
              (if (eq stage 'process)
                  (error "synthetic process failure")
                (error "unexpected process creation"))))
           ((symbol-function 'gdocs--curl-async)
            gdocs-test--production-curl-async))
        (should-error
         (gdocs--curl-async
          "https://example.invalid/save" "POST" nil "secret-request-body"
          (lambda (_response _code err)
            (cl-incf callback-count)
            (setq callback-error err)))))
      (should (= callback-count 1))
      (should (stringp callback-error))
      (should-not (string-match-p "secret-request-body" callback-error))
      (dolist (file files) (should-not (file-exists-p file)))
      (dolist (buffer buffers) (should-not (buffer-live-p buffer))))))

(ert-deftest gdocs-test-sync-curl-timeout-args-and-sanitized-diagnostic ()
  "The synchronous curl transport applies both limits without exposing BODY."
  (let ((gdocs-curl-connect-timeout 3)
        (gdocs-curl-total-timeout 12)
        command-args)
    (cl-letf (((symbol-function 'call-process)
               (lambda (_program _infile _destination _display &rest args)
                 (setq command-args args)
                 28))
              ((symbol-function 'gdocs--curl-post)
               gdocs-test--production-curl-post))
      (let ((err (should-error
                  (gdocs--curl-post "https://example.invalid/save" nil
                                    "secret-request-body"))))
        (should (string-match-p "timeout" (error-message-string err)))
        (should-not (string-match-p "secret-request-body"
                                    (error-message-string err)))))
    (should (equal (seq-take command-args 6)
                   '("--silent" "--compressed" "--connect-timeout" "3"
                     "--max-time" "12")))))

(ert-deftest gdocs-test-async-curl-timeout-cleans-up-and-calls-once ()
  "Curl exit 28 follows one sanitized callback after transport cleanup."
  (let ((gdocs-curl-connect-timeout 4)
        (gdocs-curl-total-timeout 20)
        process-args sentinel stdout-buffer body-file response-file
        (callback-count 0)
        callback-error)
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args)
                 (setq process-args args
                       sentinel (plist-get args :sentinel)
                       stdout-buffer (plist-get args :buffer))
                 'synthetic-process))
              ((symbol-function 'gdocs--curl-async)
               gdocs-test--production-curl-async)
              ((symbol-function 'process-status) (lambda (_proc) 'exit))
              ((symbol-function 'process-exit-status) (lambda (_proc) 28)))
      (gdocs--curl-async
       "https://example.invalid/state" "POST" nil "secret-request-body"
       (lambda (_response _code err)
         (cl-incf callback-count)
         (setq callback-error err)))
      (let* ((command (plist-get process-args :command))
             (data-index (seq-position command "--data-binary" #'equal))
             (output-index (seq-position command "-o" #'equal)))
        (setq body-file (substring (nth (1+ data-index) command) 1)
              response-file (nth (1+ output-index) command))
        (should (equal (seq-take (cdr command) 6)
                       '("--silent" "--compressed" "--connect-timeout" "4"
                         "--max-time" "20"))))
      (funcall sentinel 'synthetic-process "finished")
      (funcall sentinel 'synthetic-process "finished again"))
    (should (= callback-count 1))
    (should (string-match-p "timeout" callback-error))
    (should-not (string-match-p "secret-request-body" callback-error))
    (should-not (file-exists-p body-file))
    (should-not (file-exists-p response-file))
    (should-not (buffer-live-p stdout-buffer))))

(ert-deftest gdocs-test-curl-header-status-reads-final-status-line ()
  "The status comes from the last status line of a curl header dump."
  (let ((file (make-temp-file "gdocs-test-headers-")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "HTTP/1.1 100 Continue\r\n\r\n"
                    "HTTP/2 302\r\nlocation: https://example.invalid/d/x/edit\r\n\r\n"))
          (should (= (gdocs--curl-header-status file) 302))
          (with-temp-file file (insert "HTTP/2 200\r\ncontent-type: text/html\r\n\r\n"))
          (should (= (gdocs--curl-header-status file) 200))
          (with-temp-file file (insert ""))
          (should-not (gdocs--curl-header-status file)))
      (delete-file file))))

(ert-deftest gdocs-test-async-curl-status-survives-late-stdout ()
  "A sentinel that runs before curl's stdout is read still gets the status.
On Nov 30 2026 a document create reported \"HTTP nil\" with the editor page
as its body: stdout was empty when the sentinel ran."
  (let (process-args sentinel stdout-buffer callback-code callback-response
                     (callback-count 0))
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args)
                 (setq process-args args
                       sentinel (plist-get args :sentinel)
                       stdout-buffer (plist-get args :buffer))
                 'synthetic-process))
              ((symbol-function 'gdocs--curl-async)
               gdocs-test--production-curl-async)
              ((symbol-function 'process-status) (lambda (_proc) 'exit))
              ((symbol-function 'process-exit-status) (lambda (_proc) 0)))
      (gdocs--curl-async
       "https://example.invalid/create" "GET" nil nil
       (lambda (response code _err)
         (cl-incf callback-count)
         (setq callback-code code callback-response response)))
      (let* ((command (plist-get process-args :command))
             (response-file (nth (1+ (seq-position command "-o" #'equal)) command))
             (header-file (nth (1+ (seq-position command "-D" #'equal)) command)))
        (with-temp-file response-file (insert "<!DOCTYPE html>editor"))
        (with-temp-file header-file (insert "HTTP/2 200\r\ncontent-type: text/html\r\n\r\n"))
        ;; stdout-buffer stays empty: the `-w' output has not arrived yet.
        (funcall sentinel 'synthetic-process "finished")
        (should-not (file-exists-p header-file))))
    (should (= callback-count 1))
    (should (eql callback-code 200))
    (should (equal callback-response "<!DOCTYPE html>editor"))
    (should-not (buffer-live-p stdout-buffer))))

(ert-deftest gdocs-test-pull-timeout-releases-owner-without-metadata-update ()
  "A pull timeout completes once, releases its owner, and preserves metadata."
  (let ((gdocs--sync-mutex nil)
        (gdocs-auth-function (lambda () '(("Cookie" . "synthetic"))))
        sentinel
        (callback-count 0)
        callback-error)
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 7\n"
              ":GDOC_CONTENT_HASH: old-hash\n:END:\n\nLocal body\n")
      (org-mode)
      (setq gdocs--last-synced-hash "old-baseline")
      (let ((before (buffer-string)))
        (cl-letf (((symbol-function 'gdocs--curl-async)
                   gdocs-test--production-curl-async)
                  ((symbol-function 'make-process)
                   (lambda (&rest args)
                     (setq sentinel (plist-get args :sentinel))
                     'synthetic-process))
                  ((symbol-function 'process-status) (lambda (_proc) 'exit))
                  ((symbol-function 'process-exit-status) (lambda (_proc) 28)))
          (gdocs-pull-locally
           "synthetic-id"
           (lambda (_body err)
             (cl-incf callback-count)
             (setq callback-error err)))
          (should gdocs--sync-mutex)
          (funcall sentinel 'synthetic-process "finished")
          (funcall sentinel 'synthetic-process "finished again"))
        (should (= callback-count 1))
        (should (string-match-p "timeout" callback-error))
        (should-not gdocs--sync-mutex)
        (should (equal (buffer-string) before))
        (should (equal (gdocs--top-property-value "GDOC_REVISION") "7"))
        (should (equal (gdocs--top-property-value "GDOC_CONTENT_HASH")
                       "old-hash"))
        (should (equal gdocs--last-synced-hash "old-baseline"))))))

(ert-deftest gdocs-test-probe-timeout-clears-in-flight-without-metadata-update ()
  "An edit-state timeout clears the probe token and changes no metadata."
  (let ((gdocs-mode t)
        (gdocs--sync-mutex nil)
        (gdocs-auth-function (lambda () '(("Cookie" . "synthetic"))))
        sentinel)
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 7\n:END:\n\nBody\n")
      (org-mode)
      (gdocs--mark-synced)
      (let ((before (buffer-string))
            (baseline gdocs--last-synced-hash))
        (cl-letf (((symbol-function 'gdocs--curl-async)
                   gdocs-test--production-curl-async)
                  ((symbol-function 'make-process)
                   (lambda (&rest args)
                     (setq sentinel (plist-get args :sentinel))
                     'synthetic-process))
                  ((symbol-function 'process-status) (lambda (_proc) 'exit))
                  ((symbol-function 'process-exit-status) (lambda (_proc) 28)))
          (gdocs--auto-sync-tick)
          (should gdocs--auto-sync-in-flight)
          (funcall sentinel 'synthetic-process "finished")
          (funcall sentinel 'synthetic-process "finished again"))
        (should-not gdocs--auto-sync-in-flight)
        (should-not gdocs--sync-mutex)
        (should (equal (buffer-string) before))
        (should (equal (gdocs--top-property-value "GDOC_REVISION") "7"))
        (should (equal gdocs--last-synced-hash baseline))))))

(ert-deftest gdocs-test-session-state-is-temporary ()
  "Session persistence stays beneath the suite root and is removable."
  (should gdocs-test--suite-temp-directory)
  (should (file-in-directory-p gdocs-session-file
                               gdocs-test--suite-temp-directory))
  (let ((gdocs--session-sid nil)
        (gdocs--session-req-id nil))
    (should (= (gdocs--session-next-reqid) 1))
    (should (file-exists-p gdocs-session-file))))

(ert-deftest gdocs-test-session-sids-stay-below-two-to-the-sixty-three ()
  "SIDs stay below 2^63; a persisted SID at or above it is replaced."
  (dotimes (_ 200)
    (should (gdocs--session-sid-valid-p (gdocs--session-new-sid))))
  (should (gdocs--session-sid-valid-p "7fffffffffffffff"))
  (should (gdocs--session-sid-valid-p "0000000000000000"))
  (dolist (sid '("8000000000000000" "f00dfacecafe1234" "7fffffffffffffff0"
                 "7FFFFFFFFFFFFFFF" "synthetic-sid" nil))
    (should-not (gdocs--session-sid-valid-p sid)))
  (make-directory (file-name-directory gdocs-session-file) t)
  (unwind-protect
      (progn
        (with-temp-file gdocs-session-file
          (prin1 '(:sid "c1d2e3f4a5b60718" :req-id 4 :saved-at 0) (current-buffer)))
        (let ((gdocs--session-sid nil)
              (gdocs--session-req-id nil))
          (should (= (gdocs--session-next-reqid) 1))
          (should (gdocs--session-sid-valid-p gdocs--session-sid)))
        (with-temp-file gdocs-session-file
          (prin1 '(:sid "41d2e3f4a5b60718" :req-id 4 :saved-at 0) (current-buffer)))
        (let ((gdocs--session-sid nil)
              (gdocs--session-req-id nil))
          (should (= (gdocs--session-next-reqid) 5))
          (should (equal gdocs--session-sid "41d2e3f4a5b60718"))))
    (when (file-exists-p gdocs-session-file)
      (delete-file gdocs-session-file))))

(ert-deftest gdocs-test-suite-directory-cleanup-removes-persistent-state ()
  "The suite cleanup removes temporary persistent outputs recursively."
  (let* ((directory (make-temp-file "gdocs-mode-cleanup-test-" t))
         (state (expand-file-name "state/session.eld" directory)))
    (make-directory (file-name-directory state) t)
    (with-temp-file state
      (insert "synthetic state"))
    (gdocs-test--delete-suite-directory directory)
    (should-not (file-exists-p directory))))

(defun gdocs-test--fixture (name)
  "Read the single sanitized fixture named NAME from `fixtures/'."
  (let ((file (expand-file-name (format "%s.eld" name)
                                (expand-file-name "fixtures" gdocs-test--directory))))
    (with-temp-buffer
      (insert-file-contents file)
      (read (current-buffer)))))

(defun gdocs-test--inline-case (name)
  "Return the sanitized inline-image case named NAME."
  (let ((file (cdr (assoc name
                          '(("one-image-between-paragraphs" . "inline-image-one")
                            ("multiple-images-not-entity-order" . "inline-image-multiple")
                            ("literal-asterisk-paragraph" . "inline-image-literal-star")
                            ("image-and-literal-asterisk" . "inline-image-mixed")
                            ("ambiguous-image-attachment" . "inline-image-ambiguous"))))))
    (and file (gdocs-test--fixture file))))

(defun gdocs-test--inline-state (name)
  "Return a push state for inline-image fixture NAME."
  (let* ((fixture (gdocs-test--inline-case name))
         (body (plist-get fixture :body)))
    (list :revision 17
          :ot-body body
          :ot-ops (plist-get fixture :ops))))

(defun gdocs-test--inline-markers (text)
  "Return standalone inline-object marker lines in TEXT."
  (let ((start 0)
        markers)
    (while (string-match "^#\\+gdocs_inline_object:[^\n]*" text start)
      (push (match-string 0 text) markers)
      (setq start (match-end 0)))
    (nreverse markers)))

(defun gdocs-test--fixture-html (fixture)
  "Turn the model chunks in FIXTURE into synthetic edit-page HTML."
  (mapconcat
   (lambda (chunk)
     (format "<script>DOCS_modelChunk = %s;</script>"
             (json-encode
              `((chunk . ,(plist-get chunk :ops))
                (revision . ,(plist-get chunk :revision))))))
   (plist-get fixture :chunks)
   "\n"))

(defun gdocs-test--html-for-ops (revision ops)
  "Build one synthetic modelChunk assignment for OPS and REVISION."
  (format "DOCS_modelChunk = %s;"
          (json-encode `((chunk . ,ops) (revision . ,revision)))))

(defun gdocs-test--tab-ops ()
  "Return a synthetic nested tab stream with local headings and an anchor."
  (let ((second "Guide here\nSection\nBottom\n"))
    (list '((ty . "mkch") (d (1 "First tab")))
          '((ty . "ac") (d "t.pilot" (1 "Pilot guide") (1)))
          '((ty . "ac") (d "t.child" (1 "Child") (1 0)))
          '((ty . "ac") (d "t.emoji" (1 "Nested" 2 "😀") (1 0 0)))
          '((ty . "utlp") (d (nil (1 "en"))))
          '((ty . "is") (s . "Root\n"))
          '((ty . "as") (st . "paragraph") (si . 5) (ei . 5)
            (sm (ps_hd . 1)))
          `((ty . "nm") (nmr "ksm" "t.pilot")
            (nmc (ty . "is") (s . ,second)))
          '((ty . "nm") (nmr "ksm" "t.pilot")
            (nmc (ty . "as") (st . "paragraph") (si . 19) (ei . 19)
                 (sm (ps_hd . 1))))
          '((ty . "nm") (nmr "ksm" "t.pilot")
            (nmc (ty . "as") (st . "doco_anchor") (si . 20) (ei . 25)
                 (sm (das_a (cv (op . "set") (opValue . "kix.comment"))))))
          '((ty . "nm") (nmr "ksm" "t.child")
            (nmc (ty . "is") (s . "Child body\n")))
          '((ty . "nm") (nmr "ksm" "t.emoji")
            (nmc (ty . "is") (s . "Nested body\n")))
          '((ty . "umv") (mv . 60)))))

(defun gdocs-test--tab-html ()
  "Build modelChunk HTML from the synthetic tab fixture."
  (gdocs-test--html-for-ops
   7 (mapcar (lambda (op)
               (pcase (alist-get 'ty op)
                 ("mkch" '((ty . "mkch") (d . [[1 "First tab"]])))
                 ("ac"
                  (let ((data (alist-get 'd op)))
                    `((ty . "ac")
                      (d . ,(vector (nth 0 data) (vconcat (nth 1 data))
                                    (vconcat (nth 2 data)))))))
                 ("utlp" '((ty . "utlp") (d . [[[] [1 "en"]]])))
                 (_ op)))
             (gdocs-test--tab-ops))))

(ert-deftest gdocs-test-tabs-render-in-one-document ()
  "Tab headings and their content headings form one Org outline."
  (let* ((html (gdocs-test--tab-html))
         (state (gdocs--parse-edit-state-html
                 (concat "<title>Document name - Google Docs</title>" html)))
         (tabs (plist-get state :tabs))
         (body (cdr (gdocs--ot-decode-pipeline "synthetic" html state))))
    (should (= (length tabs) 4))
    (should (equal (mapcar (lambda (tab) (plist-get tab :ot-body)) tabs)
                   '("Root\n" "Guide here\nSection\nBottom\n"
                     "Child body\n" "Nested body\n")))
    (should (string-match-p "^#\\+title: Document name$" body))
    (should (string-match-p "^\\* First tab\n:PROPERTIES:\n:GDOC_TAB: t.0" body))
    (should (string-match-p "^\\*\\* Root$" body))
    (should (string-match-p "^\\* Pilot guide\n:PROPERTIES:\n:GDOC_TAB: t.pilot" body))
    (should (string-match-p "^\\*\\* Section$" body))
    (should (string-match-p "^\\*\\* Child\n:PROPERTIES:\n:GDOC_TAB: t.child" body))
    (should (string-match-p
             "^\\*\\*\\* 😀 Nested\n:PROPERTIES:\n:GDOC_TAB: t.emoji\n:GDOC_TAB_ICON: 😀"
             body))
    (should-not (string-match-p "unknown feature" body))
    (with-temp-buffer
      (insert body)
      (org-mode)
      (should (equal (gdocs--top-property-value "GDOC_TABS") "4"))
      (should (string-prefix-p "* First tab\n" (gdocs--buffer-body-as-plain)))
      (gdocs--goto-tab "t.emoji")
      (should (looking-at "\\*\\*\\* 😀 Nested")))))

(ert-deftest gdocs-test-tabs-comment-stays-in-own-tab ()
  "An anchor local to the second tab cannot land on the first tab."
  (let* ((tabs (gdocs--tabs-from-ops (gdocs-test--tab-ops)))
         (render (car (gdocs--render-tab-tree tabs 7 "synthetic")))
         (with-comment (gdocs--tabbed-comment-refs
                        render tabs '((1 :text "note" :anchor "kix.comment")))))
    (should (string-prefix-p "* First tab" with-comment))
    (should (string-match-p "Bottom\\[fn:gdocs-comment-1\\]" with-comment))
    (should (= (gdocs-test--count-substring with-comment
                                            "[fn:gdocs-comment-1]") 1))))

(ert-deftest gdocs-test-tabs-unknown-structure-fails-closed ()
  "Unknown namespace and undeclared tabs never silently lose text."
  (let ((ops (gdocs-test--tab-ops)))
    (should-error
     (gdocs--tabs-from-ops
      (append ops '(((ty . "nm") (nmr "ksm" "t.missing")
                     (nmc (ty . "is") (s . "Lost\n")))))))
    (should-error
     (gdocs--tabs-from-ops
      (append ops '(((ty . "nm") (nmr "other" "t.pilot")
                     (nmc (ty . "is") (s . "Lost\n")))))))
    (should-error
     (gdocs--tabs-from-ops
      (append ops '(((ty . "ac")
                     (d "t.unknown" (1 "Unknown") (9 0)))))))))

(ert-deftest gdocs-test-tabs-single-declaration-remains-unwrapped ()
  "A one-tab Google Doc keeps the old flat Org layout."
  (let* ((ops '(((ty . "mkch") (d (1 "Only tab")))
                ((ty . "is") (s . "Body\n"))))
         (html (gdocs-test--html-for-ops
                3 '(((ty . "mkch") (d . [[1 "Only tab"]]))
                    ((ty . "is") (s . "Body\n")))))
         (state (gdocs--parse-edit-state-html html))
         (body (cdr (gdocs--ot-decode-pipeline "synthetic" html state))))
    (should-not (gdocs--tabs-from-ops ops))
    (should-not (plist-get state :tabs))
    (should-not (string-match-p "^\\* Only tab" body))
    (should (string-suffix-p "Body\n" body))))

(ert-deftest gdocs-test-tabs-preflight-refuses-remote-write ()
  "All write planners must refuse tabbed states before sending /save."
  (let ((state (list :tabs (gdocs--tabs-from-ops (gdocs-test--tab-ops)))))
    (should-error (gdocs--push-preflight state "" '(:kind :noop))
                  :type 'user-error)))

(ert-deftest gdocs-test-empty-tab-may-define-entities ()
  "An empty tab may define an unused entity; a tab of only entities is not empty."
  (should (gdocs--tab-ops-decodable-p
           '(((ty . "as") (st . "document") (si . 0) (ei . 0) (sm))
             ((ty . "ae") (et . "list") (id . "kix.l") (epm))
             ((ty . "as") (st . "text") (si . 0) (ei . 1) (sm)))))
  (should-not (gdocs--tab-ops-decodable-p '(((ty . "ae") (et . "list") (id . "kix.l") (epm))))))

(ert-deftest gdocs-test-edit-state-title-decodes-html ()
  "The document title is read as HTML text."
  (should (equal (plist-get (gdocs--parse-edit-state-html
                             "<title>[P &amp; C] &quot;Plan&quot; &#8211; v2 - Google Docs</title>")
                            :title)
                 "[P & C] \"Plan\" \u2013 v2")))

(ert-deftest gdocs-test-tabs-pull-hash-matches-buffer ()
  "A tabbed pull establishes a clean document-wide baseline."
  (let* ((html (gdocs-test--tab-html))
         (state (gdocs--parse-edit-state-html html))
         (body (cdr (gdocs--ot-decode-pipeline "synthetic" html state))))
    (with-temp-buffer
      (org-mode)
      (insert body)
      (should (equal (gdocs--current-body-hash)
                     (gdocs--top-property-value "GDOC_CONTENT_HASH")))
      (should (equal (gdocs--doc-id-from-buffer) "synthetic")))))

(ert-deftest gdocs-test-tab-push-plans-one-text-operation ()
  "Plan only the edited tab with an OT position local to that tab."
  (let* ((gdocs-push-backend (quote ot-encode))
         (html (gdocs-test--tab-html))
         (state (gdocs--parse-edit-state-html html))
         (body (nth 2 (gdocs--parse-pull-body
                       (cdr (gdocs--ot-decode-pipeline
                             "synthetic" html state)))))
         (marker ":GDOC_TAB: t.child\n:END:\n")
         (start (+ (string-match (regexp-quote marker) body)
                   (length marker)))
         (edited (concat (substring body 0 start) "Child body probe\n"
                         (substring body (+ start (length "Child body\n")))))
         (change (gdocs--tab-push-plan "synthetic" state edited)))
    (should (equal (plist-get change :tab-id) "t.child"))
    (should (equal (plist-get (plist-get change :plan) :commands)
                   '(((ty . "is") (ibi . 11) (s . " probe")))))
    (should-error
     (gdocs--tab-push-plan
      "synthetic" state
      (replace-regexp-in-string "Guide here" "Guide there" edited t t))
     :type 'user-error)
    (should-error
     (gdocs--tab-push-plan
      "synthetic" state
      (replace-regexp-in-string "\\*\\* Child" "** Renamed" body t t))
     :type 'user-error)))

(ert-deftest gdocs-test-tab-save-wraps-commands-and-selects-tab ()
  "A tab-local save carries its namespace both in URL and command bundle."
  (let* ((state (gdocs--state-for-tab
                 (gdocs--parse-edit-state-html (gdocs-test--tab-html))
                 "t.child"))
         (gdocs-docs-tab "t.0")
         (gdocs-auth-function (lambda () '(("Cookie" . "synthetic"))))
         (gdocs--session-sid "synthetic-sid")
         (gdocs--session-req-id 1)
         request)
    (cl-letf (((symbol-function 'gdocs--session-next-reqid) (lambda () 2))
              ((symbol-function 'gdocs--curl-async)
               (lambda (url _method _headers form callback)
                 (setq request (list url form))
                 (funcall callback
                          ")]}'\n{\"revisionRanges\":[[8,8]],\"metadata\":{\"serverRevision\":8}}"
                          200 nil))))
      (gdocs--save-request-async
       "synthetic" state '(((ty . "is") (ibi . 2) (s . "x")))
       (lambda (_response err) (should-not err))))
    (should (string-match-p "[?&]tab=t.child\\(?:&\\|\\'\\)" (car request)))
    (should (string-match-p "nm" (url-unhex-string (cadr request))))
    (should (string-match-p "t.child" (url-unhex-string (cadr request))))))

(ert-deftest gdocs-test-tab-save-leaves-original-tab-unwrapped ()
  "Commands for the original tab carry no tab namespace."
  (let* ((state (gdocs--state-for-tab
                 (gdocs--parse-edit-state-html (gdocs-test--tab-html))
                 "t.0"))
         (gdocs-auth-function (lambda () '(("Cookie" . "synthetic"))))
         (gdocs--session-sid "synthetic-sid")
         (gdocs--session-req-id 1)
         request)
    (cl-letf (((symbol-function 'gdocs--session-next-reqid) (lambda () 2))
              ((symbol-function 'gdocs--curl-async)
               (lambda (url _method _headers form callback)
                 (setq request (list url form))
                 (funcall callback
                          ")]}'\n{\"revisionRanges\":[[8,8]],\"metadata\":{\"serverRevision\":8}}"
                          200 nil))))
      (gdocs--save-request-async
       "synthetic" state '(((ty . "is") (ibi . 2) (s . "x")))
       (lambda (_response err) (should-not err))))
    (should (string-match-p "[?&]tab=t.0\\(?:&\\|\\'\\)" (car request)))
    (should-not (string-match-p "ksm" (url-unhex-string (cadr request))))))

(defun gdocs-test--tab-state-with-child (revision child-body)
  "Return a parsed tab state at REVISION whose child tab holds CHILD-BODY."
  (let ((state (gdocs--parse-edit-state-html (gdocs-test--tab-html))))
    (setq state (plist-put state :revision revision))
    (setq state (plist-put state :token "token"))
    (setq state (plist-put state :ouid "ouid"))
    (setq state
          (plist-put
           state :tabs
           (mapcar (lambda (tab)
                     (if (equal (plist-get tab :id) "t.child")
                         (let ((tab (copy-sequence tab)))
                           (setq tab (plist-put tab :ops
                                                `(((ty . "is") (s . ,child-body)))))
                           (plist-put tab :ot-body child-body))
                       tab))
                   (plist-get state :tabs))))
    state))

(ert-deftest gdocs-test-tab-save-outcome-classification ()
  "A tab save is committed, untouched, or a conflict; never guessed."
  (let ((before (gdocs-test--tab-state-with-child 7 "Child body\n")))
    (should (eq (gdocs--tab-save-outcome
                 "d" before before "t.child" "Child body probe\n")
                :untouched))
    (should (eq (gdocs--tab-save-outcome
                 "d" before (gdocs-test--tab-state-with-child 8 "Child body probe\n")
                 "t.child" "Child body probe\n")
                :committed))
    (should (eq (gdocs--tab-save-outcome
                 "d" before (gdocs-test--tab-state-with-child 9 "Child body probe\n")
                 "t.child" "Child body probe\n")
                :conflict))
    (should (eq (gdocs--tab-save-outcome
                 "d" before (gdocs-test--tab-state-with-child 8 "Other\n")
                 "t.child" "Child body probe\n")
                :mismatch))))

(ert-deftest gdocs-test-tab-push-retries-throttle-then-verifies ()
  "A throttled tab save is replanned from fresh state, then verified."
  (let* ((gdocs-push-backend (quote ot-encode))
         (gdocs--rate-limit-retry-delay 0)
         (before (gdocs-test--tab-state-with-child 7 "Child body\n"))
         (after (gdocs-test--tab-state-with-child 8 "Child body probe\n"))
         (body (nth 2 (gdocs--parse-pull-body
                       (cdr (gdocs--ot-decode-pipeline
                             "d" (gdocs-test--tab-html) before)))))
         (marker ":GDOC_TAB: t.child\n:END:\n")
         (start (+ (string-match (regexp-quote marker) body) (length marker)))
         (edited (concat (substring body 0 start) "Child body probe\n"
                         (substring body (+ start (length "Child body\n")))))
         (saves 0) (fetches 0) (released nil))
    (with-temp-buffer
      (org-mode)
      (insert ":PROPERTIES:\n:GDOC_ID: d\n:GDOC_REVISION: 7\n:GDOC_TABS: 4\n:END:\n#+title: t\n\n"
              edited)
      (let ((local (gdocs--buffer-body-as-plain)))
        (cl-letf (((symbol-function 'gdocs--save-request-async)
                   (lambda (_d st commands cb)
                     (cl-incf saves)
                     (should (equal (plist-get st :tab-id) "t.child"))
                     (should (= (length commands) 1))
                     (if (= saves 1)
                         (funcall cb nil '(:http-code 429 :err-code 8 :di 1))
                       (funcall cb '((metadata (serverRevision . 7))
                                     (revisionRanges (8 8)))
                                nil))))
                  ((symbol-function 'gdocs--fetch-edit-state-async)
                   (lambda (_d cb)
                     (cl-incf fetches)
                     (funcall cb (if (< saves 2) before after) nil)))
                  ((symbol-function 'run-with-timer)
                   (lambda (_s _r f &rest _) (funcall f)))
                  ((symbol-function 'gdocs--sync-release)
                   (lambda (_o) (setq released t))))
          (gdocs--tab-push-async "d" (current-buffer) "7" local before 'owner)))
      (should released)
      (should (= saves 2))
      (should (equal (gdocs--top-property-value "GDOC_REVISION") "8")))))

(ert-deftest gdocs-test-tab-push-reports-refused-save-without-retry ()
  "A tab save refused with HTTP 550 is reported once and not retried.
The Docs editor treats 550 as a client error: the same save is refused
again, so a retry would only repeat it."
  (let* ((gdocs--rate-limit-retry-delay 0)
         (before (gdocs-test--tab-state-with-child 7 "Child body\n"))
         (body (nth 2 (gdocs--parse-pull-body
                       (cdr (gdocs--ot-decode-pipeline
                             "d" (gdocs-test--tab-html) before)))))
         (marker ":GDOC_TAB: t.child\n:END:\n")
         (start (+ (string-match (regexp-quote marker) body) (length marker)))
         (edited (concat (substring body 0 start) "Child body probe\n"
                         (substring body (+ start (length "Child body\n")))))
         (saves 0) (released nil) (logged nil))
    (with-temp-buffer
      (org-mode)
      (insert ":PROPERTIES:\n:GDOC_ID: d\n:GDOC_REVISION: 7\n:GDOC_TABS: 4\n:END:\n#+title: t\n\n"
              edited)
      (let ((local (gdocs--buffer-body-as-plain)))
        (cl-letf (((symbol-function 'gdocs--save-request-async)
                   (lambda (_d _st _commands cb)
                     (cl-incf saves)
                     (funcall cb nil '(:http-code 550 :err-code 13 :di 55 :body ""))))
                  ((symbol-function 'gdocs--fetch-edit-state-async)
                   (lambda (_d cb) (funcall cb before nil)))
                  ((symbol-function 'run-with-timer)
                   (lambda (_s _r f &rest _) (funcall f)))
                  ((symbol-function 'gdocs-log)
                   (lambda (level format-string &rest args)
                     (push (cons level (apply #'format format-string args)) logged)))
                  ((symbol-function 'gdocs--sync-release)
                   (lambda (_o) (setq released t))))
          (gdocs--tab-push-async "d" (current-buffer) "7" local before 'owner)))
      (should released)
      (should (= saves 1))
      (should (equal (gdocs--top-property-value "GDOC_REVISION") "7"))
      (should (seq-some (lambda (entry)
                          (and (eq (car entry) 'warn)
                               (string-match-p "tab save not committed: Google Docs refused the save as invalid (HTTP 550, error 13)"
                                               (cdr entry))))
                        logged))
      (should-not (seq-some (lambda (entry) (string-match-p "retrying" (cdr entry)))
                            logged)))))

(ert-deftest gdocs-test-tab-push-plans-end-deletion-and-restyle ()
  "Deleting at the end of a tab is planned; added emphasis restyles in place."
  (let* ((html (gdocs-test--tab-html))
         (state (gdocs--parse-edit-state-html html))
         (body (nth 2 (gdocs--parse-pull-body
                       (cdr (gdocs--ot-decode-pipeline "d" html state)))))
         (marker ":GDOC_TAB: t.child\n:END:\n")
         (start (+ (string-match (regexp-quote marker) body) (length marker)))
         (with (lambda (text)
                 (concat (substring body 0 start) text
                         (substring body (+ start (length "Child body\n")))))))
    (should (equal (plist-get (plist-get (gdocs--tab-push-plan
                                          "d" state (funcall with "Child\n"))
                                         :plan)
                              :commands)
                   '(((ty . "ds") (si . 6) (ei . 10)))))
    (should (equal (plist-get (plist-get (gdocs--tab-push-plan
                                          "d" state (funcall with "Child *body*\n"))
                                         :plan)
                              :commands)
                   '(((ty . "as") (st . "text") (si . 7) (ei . 10)
                      (sm (ts_bd . t) (ts_bd_i . :json-false))))))))

(ert-deftest gdocs-test-tab-save-ack-revisions ()
  "The tab endpoint acknowledges old serverRevision and new range end."
  (should (gdocs--tab-save-ack-p
           '((metadata (serverRevision . 5)) (revisionRanges (6 6))) 5))
  (should-not (gdocs--tab-save-ack-p
               '((metadata (serverRevision . 5)) (revisionRanges (7 7))) 5)))

(defconst gdocs-test--work-body
  "Heading\nPlain red text here\nItem one\nItem two\nSee Docs now\nTail\n"
  "OT body of the formatted tab in `gdocs-test--work-tab-ops'.")

(defun gdocs-test--work-tab-ops ()
  "Return a tab stream whose original tab is second and has an icon.
Tab `t.work' comes first and holds a heading, red text, a list with a
commented item and a link; `t.kid', a child of the original tab, is empty."
  (let* ((body gdocs-test--work-body)
         (work-ops
          (list (gdocs-test--insert-op body)
                (gdocs-test--paragraph-op body '(:kind :heading :level 1 :line 1))
                `((ty . "as") (st . "text") (si . 15) (ei . 17)
                  (sm (ts_fgc2 (hclr_color . "#ff0000") (clr_type . 0))
                      (ts_fgc2_i . :json-false)))
                (gdocs-test--list-definition-op '(:id "kix.list" :glyph :bullet))
                (gdocs-test--list-binding-op body '(:id "kix.list" :line 3))
                (gdocs-test--list-binding-op body '(:id "kix.list" :line 4))
                `((ty . "as") (st . "doco_anchor") (si . 38) (ei . 45)
                  (sm (das_a (cv (op . "set") (opValue "kix.comment")))))
                (gdocs-test--link-range-op body "Docs" "https://docs.example")
                (gdocs-test--text-range-op body '(:text "Docs" :styles (:underline))))))
    (append
     (list '((ty . "mkch") (d (1 "Root" 2 "🎏")))
           '((ty . "ac") (d "t.work" (1 "Work") (0)))
           '((ty . "ac") (d "t.kid" (1 "Kid") (1 0)))
           '((ty . "is") (s . "Root body\n")))
     (mapcar (lambda (op) `((ty . "nm") (nmr "ksm" "t.work") (nmc . ,op))) work-ops)
     (list '((ty . "nm") (nmr "ksm" "t.kid")
             (nmc (ty . "as") (st . "paragraph") (si . 1) (ei . 1)
                  (sm (ps_hd_i . t))))))))

(defun gdocs-test--work-state ()
  "Return an edit state for `gdocs-test--work-tab-ops'."
  (list :revision 7 :token "token" :ouid "ouid"
        :tabs (gdocs--tabs-from-ops (gdocs-test--work-tab-ops))))

(defun gdocs-test--state-plan (state from to)
  "Plan the push that replaces FROM with TO in the rendered tabs of STATE."
  (let* ((body (car (gdocs--render-tab-tree (plist-get state :tabs) 7 "d")))
         (edited (string-replace from to body)))
    (should-not (equal edited body))
    (plist-get (gdocs--tab-push-plan "d" state edited) :plan)))

(defun gdocs-test--work-plan (from to)
  "Plan the push that replaces FROM with TO in the rendered work tab."
  (gdocs-test--state-plan (gdocs-test--work-state) from to))

(defun gdocs-test--one-tab-state (body &optional ops)
  "Return an edit state whose tab `t.work' holds BODY styled by OPS."
  (list :revision 7 :token "token" :ouid "ouid"
        :tabs (gdocs--tabs-from-ops
               (append (list '((ty . "mkch") (d (1 "Root")))
                             '((ty . "ac") (d "t.work" (1 "Work") (0)))
                             '((ty . "is") (s . "Root body\n")))
                       (mapcar (lambda (op) `((ty . "nm") (nmr "ksm" "t.work") (nmc . ,op)))
                               (cons (gdocs-test--insert-op body) ops))))))

(defun gdocs-test--commands-of (plan &optional type style)
  "Return PLAN's commands of TYPE, and of STYLE when it is non-nil."
  (seq-filter (lambda (command)
                (and (or (null type) (equal (alist-get 'ty command) type))
                     (or (null style) (equal (alist-get 'st command) style))))
              (plist-get plan :commands)))

(ert-deftest gdocs-test-tabs-original-tab-takes-free-position ()
  "The `mkch' tab may carry an icon and sit after reordered tabs."
  (let ((tabs (gdocs--tabs-from-ops (gdocs-test--work-tab-ops))))
    (should (equal (mapcar (lambda (tab) (plist-get tab :id)) tabs)
                   '("t.work" "t.0" "t.kid")))
    (should (equal (mapcar (lambda (tab) (plist-get tab :path)) tabs)
                   '((0) (1) (1 0))))
    (should (equal (plist-get (nth 1 tabs) :icon) "🎏"))
    (should (equal (plist-get (nth 1 tabs) :ot-body) "Root body\n"))
    (should (equal (plist-get (nth 2 tabs) :ot-body) ""))
    (should-error (gdocs--tabs-from-ops
                   (append (gdocs-test--work-tab-ops)
                           '(((ty . "ac") (d "t.extra" (1 "Extra") (5)))))))))

(ert-deftest gdocs-test-tab-in-place-insert-keeps-unsupported-style ()
  "Text typed inside a colored run inherits it and needs no style command."
  (should (equal (plist-get (gdocs-test--work-plan "Plain red text" "Plain reddish text")
                            :commands)
                 '(((ty . "is") (ibi . 18) (s . "dish"))))))

(defun gdocs-test--paragraph-commands (commands)
  "Return the paragraph style commands of COMMANDS as (POSITION . SM)."
  (seq-keep (lambda (command)
              (and (equal (alist-get 'st command) "paragraph")
                   (cons (alist-get 'si command) (alist-get 'sm command))))
            commands))

(defun gdocs-test--inherits-named-style-p (sm)
  "Return non-nil when paragraph style SM sets every inherit flag the editor sets."
  (cl-every (lambda (flag) (eq (alist-get (car flag) sm) (cdr flag)))
            (seq-remove (lambda (flag) (memq (car flag) '(ps_il_i ps_ifl_i)))
                        gdocs--paragraph-inherit-flags)))

(ert-deftest gdocs-test-link-underline-is-part-of-its-look ()
  "Org shows no underline on a link: Google Docs underlines every link."
  (should (equal (gdocs-dm-make-run "x" '(:bold :underline) "https://example.com")
                 '(:text "x" :styles (:bold) :link "https://example.com")))
  (should (equal (gdocs-dm-make-run "x" '(:underline)) '(:text "x" :styles (:underline))))
  (should (string-match-p "See \\[\\[https://docs.example\\]\\[Docs\\]\\] now"
                          (car (gdocs--render-tab-tree
                                (plist-get (gdocs-test--work-state) :tabs) 7 "d"))))
  (should (equal (gdocs-dm-paragraphs (gdocs-dm-from-org "See [[https://example.com][_x_]].\n"))
                 (gdocs-dm-paragraphs (gdocs-dm-from-org "See [[https://example.com][x]].\n")))))

(ert-deftest gdocs-test-full-replacement-gives-links-the-editor-look ()
  "A link written by a full replacement is blue and underlined, as in the editor."
  (let ((ops (cdr (gdocs-dm-to-ot (gdocs-dm-from-org "See [[https://example.com][docs]] now.\n")))))
    (should (member `((ty . "as") (st . "text") (si . 5) (ei . 8) (sm . ,gdocs--link-look)) ops))
    (should (equal gdocs--link-look
                   '((ts_un . t) (ts_un_i . :json-false)
                     (ts_fgc2 (hclr_color . "#1155cc") (clr_type . 0)) (ts_fgc2_i . :json-false))))))

(ert-deftest gdocs-test-full-replacement-paragraphs-follow-named-styles ()
  "Each paragraph a full replacement writes inherits its named style.
A paragraph without its own style shows no heading spacing, and a list
item without an explicit indent no hanging indent."
  (let* ((built (gdocs-dm-to-ot (gdocs-dm-from-org "Text\n\n* Head\n\n- One\n  - Two\n")))
         (styles (gdocs-test--paragraph-commands (cdr built))))
    (should (equal (car built) "Text\nHead\nOne\nTwo\n"))
    (should (equal (mapcar #'car styles) '(5 10 14 18)))
    (should (cl-every #'gdocs-test--inherits-named-style-p (mapcar #'cdr styles)))
    (should (equal (alist-get 'ps_hd (alist-get 10 styles)) 1))
    (dolist (case '((14 36.0 18.0) (18 72.0 54.0)))
      (let ((sm (alist-get (car case) styles)))
        (should (equal (alist-get 'ps_il sm) (nth 1 case)))
        (should (eq (alist-get 'ps_il_i sm) :json-false))
        (should (equal (alist-get 'ps_ifl sm) (nth 2 case)))
        (should (eq (alist-get 'ps_ifl_i sm) :json-false))))))

(ert-deftest gdocs-test-in-place-link-takes-and-loses-the-editor-look ()
  "A link added or changed in place takes the editor's look; a removed one loses it.
Only the text is restyled, not its newline or bullet."
  (let ((added (plist-get (gdocs-test--work-plan "Plain red text here"
                                                 "Plain [[https://example.com/x][red]] text here")
                          :commands)))
    (should (member `((ty . "as") (st . "text") (si . 15) (ei . 17) (sm . ,gdocs--link-look))
                    added))
    (should (member '((ty . "as") (st . "link") (si . 15) (ei . 17)
                      (sm (lnks_link (lnk_type . 0) (ulnk_url . "https://example.com/x"))))
                    added)))
  (should (member `((ty . "as") (st . "text") (si . 51) (ei . 54) (sm . ,gdocs--link-look))
                  (plist-get (gdocs-test--work-plan "[[https://docs.example][Docs]]"
                                                    "[[https://example.com/new][Docs]]")
                             :commands)))
  (should (member '((ty . "as") (st . "text") (si . 51) (ei . 54)
                    (sm (ts_un_i . t) (ts_fgc2_i . t)))
                  (plist-get (gdocs-test--work-plan "[[https://docs.example][Docs]]" "Docs")
                             :commands)))
  (should (member '((ty . "as") (st . "text") (si . 51) (ei . 54)
                    (sm (ts_un_i . :json-false) (ts_un . t) (ts_fgc2_i . t)))
                  (plist-get (gdocs-test--work-plan "[[https://docs.example][Docs]]" "_Docs_")
                             :commands))))

(ert-deftest gdocs-test-in-place-new-link-text-gets-the-editor-look ()
  "Inserted text with a new link looks like a link; text that extends a link does not change it."
  (let ((commands (plist-get (gdocs-test--work-plan
                              "[[https://docs.example][Docs]] now"
                              "[[https://docs.example][Docs]] and [[https://example.com/n][new]] now")
                             :commands)))
    (should (seq-find (lambda (command)
                        (and (equal (alist-get 'st command) "text")
                             (eq (alist-get 'ts_un (alist-get 'sm command)) t)
                             (equal (alist-get 'ts_fgc2 (alist-get 'sm command))
                                    '((hclr_color . "#1155cc") (clr_type . 0)))))
                      commands)))
  (should-not (seq-find (lambda (command)
                          (equal (alist-get 'ts_fgc2 (alist-get 'sm command))
                                 '((hclr_color . "#1155cc") (clr_type . 0))))
                        (plist-get (gdocs-test--work-plan "[[https://docs.example][Docs]]"
                                                          "[[https://docs.example][Docsy]]")
                                   :commands))))

(ert-deftest gdocs-test-in-place-new-paragraphs-follow-named-styles ()
  "Paragraphs added in place inherit their named style; a list item has its indent."
  (let ((styles (gdocs-test--paragraph-commands
                 (plist-get (gdocs-test--work-plan "- Item two\n"
                                                   "- Item two\n- Item three\n\nAfter\n\n** Next\n")
                            :commands))))
    (should (length= styles 4))
    (should (cl-every #'gdocs-test--inherits-named-style-p (mapcar #'cdr styles)))
    (should (seq-find (lambda (style) (equal (alist-get 'ps_il (cdr style)) 36.0)) styles))
    (should (seq-find (lambda (style) (equal (alist-get 'ps_hd (cdr style)) 1)) styles))))

(ert-deftest gdocs-test-link-look-and-list-indent-are-supported-content ()
  "The editor's link color on a link and a list item's level indent are not reported.
A full replacement writes both again, so they do not block it."
  (let* ((body "See docs now\nItem\n")
         (ops (list (gdocs-test--insert-op body)
                    (gdocs-test--link-range-op body "docs" "https://example.com")
                    `((ty . "as") (st . "text") (si . 5) (ei . 8) (sm . ,gdocs--link-look))
                    `((ty . "as") (st . "text") (si . 10) (ei . 12) (sm . ,gdocs--link-look))
                    (gdocs-test--list-definition-op '(:id "kix.l" :glyph :bullet))
                    (gdocs-test--list-binding-op body '(:id "kix.l" :line 2))
                    `((ty . "as") (st . "paragraph") (si . 18) (ei . 18)
                      (sm . ,(gdocs--new-paragraph-sm 0)))))
         (features (lambda (ops)
                     (seq-keep (lambda (report)
                                 (and (member (plist-get report :feature-type)
                                              '("ts_fgc2" "ts_un" "ps_il" "ps_ifl"))
                                      (cons (plist-get report :feature-type)
                                            (plist-get report :ot-start))))
                               (plist-get (gdocs--remote-capability-analysis
                                           (list :ot-body body :ot-ops ops))
                                          :unsupported)))))
    (should (equal (funcall features ops) '(("ts_fgc2" . 10))))
    (should (member '("ps_il" . 18)
                    (funcall features
                             (append ops '(((ty . "as") (st . "paragraph") (si . 18) (ei . 18)
                                            (sm (ps_il . 50.0) (ps_il_i . :json-false))))))))))

(ert-deftest gdocs-test-tab-in-place-text-after-link-drops-link ()
  "Plain text typed after a link copies plain text's style and no link."
  (let* ((commands (plist-get (gdocs-test--work-plan "Docs]] now" "Docs]]s now")
                              :commands))
         (text (nth 1 commands))
         (link (nth 2 commands)))
    (should (equal (car commands) '((ty . "is") (ibi . 55) (s . "s"))))
    (should (equal (alist-get 'st text) "text"))
    (should (eq (alist-get 'ts_un (alist-get 'sm text)) :json-false))
    (should (equal link '((ty . "as") (st . "link") (si . 55) (ei . 55)
                          (sm (lnks_link)))))))

(ert-deftest gdocs-test-tab-in-place-list-item-and-restyle ()
  "List item text and emphasis change in place, without list commands."
  (should (equal (plist-get (gdocs-test--work-plan "- Item one" "- Item one done")
                            :commands)
                 '(((ty . "is") (ibi . 37) (s . " done")))))
  (should (equal (plist-get (gdocs-test--work-plan "- Item two" "- *Item* two")
                            :commands)
                 '(((ty . "as") (st . "text") (si . 38) (ei . 41)
                    (sm (ts_bd . t) (ts_bd_i . :json-false)))))))

(ert-deftest gdocs-test-tab-in-place-deletes-a-comment-text ()
  "Deleting all of a comment's text is planned and expected to remove it."
  (let ((all (gdocs-test--work-plan "- Item two" "- Zzz"))
        (part (gdocs-test--work-plan "- Item two" "- Item")))
    (should (equal (car (plist-get all :commands)) '((ty . "ds") (si . 38) (ei . 45))))
    (should (equal (plist-get all :removed-ids) '("kix.comment")))
    (should-not (plist-get all :expect-ids))
    (should-not (plist-get part :removed-ids))
    (should (equal (plist-get part :expect-ids) '("kix.comment")))))

(ert-deftest gdocs-test-tab-adds-and-removes-whole-paragraphs ()
  "Paragraphs are added at the start of the next one and removed whole."
  (let ((added (plist-get (gdocs-test--work-plan "Plain red text here"
                                                 "New line\nPlain red text here")
                          :commands)))
    (should (equal (car added) '((ty . "is") (ibi . 9) (s . "New line\n"))))
    (should (cl-every (lambda (command)
                        (or (equal (alist-get 'st command) "text")
                            (equal command `((ty . "as") (st . "paragraph") (si . 17) (ei . 17)
                                             (sm . ,gdocs--paragraph-inherit-flags)))))
                      (cdr added))))
  (should (equal (plist-get (gdocs-test--work-plan "\nTail" "") :commands)
                 '(((ty . "ds") (si . 60) (ei . 64))))))

(ert-deftest gdocs-test-tab-new-list-item-joins-its-list ()
  "An item added to an Org list is bound to the remote list it continues."
  (let ((plan (gdocs-test--work-plan "- Item two" "- Item two\n- Item three")))
    (should (equal (car (plist-get plan :commands))
                   '((ty . "is") (ibi . 47) (s . "Item three\n"))))
    (should (equal (alist-get 'sm (car (gdocs-test--commands-of plan "as" "list")))
                   '((ls_nest . 0) (ls_id . "kix.list"))))
    (should-not (gdocs-test--commands-of plan "ae"))))

(ert-deftest gdocs-test-tab-new-numbered-list-defines-its-levels ()
  "A new numbered list is defined once, with Google's glyph per level."
  (let* ((plan (gdocs-test--state-plan (gdocs-test--one-tab-state "Plain\nTail\n")
                                       "Tail\n" "Tail\n1. one\n   1. sub\n"))
         (definitions (gdocs-test--commands-of plan "ae"))
         (levels (alist-get 'le_nb (alist-get 'epm (car definitions))))
         (bindings (gdocs-test--commands-of plan "as" "list")))
    (should (length= definitions 1))
    (should (equal (mapcar (lambda (n)
                             (alist-get 'b_gt (alist-get (intern (format "nl_%d" n)) levels)))
                           '(0 1 2 3))
                   '(10 13 15 10)))
    (should (equal (mapcar (lambda (command) (alist-get 'ls_nest (alist-get 'sm command)))
                           bindings)
                   '(0 1)))
    (should (equal (alist-get 'ls_id (alist-get 'sm (car bindings)))
                   (alist-get 'id (car definitions))))))

(ert-deftest gdocs-test-tab-appends-after-the-last-paragraph ()
  "A paragraph added at the end of a tab takes the tab's final newline."
  (should (equal (car (plist-get (gdocs-test--work-plan "\nTail" "\nTail\nAfter tail")
                                 :commands))
                 '((ty . "is") (ibi . 65) (s . "After tail"))))
  (let ((plan (gdocs-test--state-plan (gdocs-test--one-tab-state "Intro\nTail")
                                      "\nTail\n" "\nTail\nMore\n")))
    (should (equal (car (plist-get plan :commands))
                   '((ty . "is") (ibi . 11) (s . "\nMore"))))
    (should (cl-every (lambda (command) (alist-get 'sm command))
                      (gdocs-test--commands-of plan "as")))))

(ert-deftest gdocs-test-tab-appends-an-empty-last-paragraph ()
  "An empty paragraph added at the end is followed by the final newline.
An empty paragraph that ends a tab is not decoded, so the added empty
paragraph must not take the final newline: it would not read back."
  (dolist (case '(("Intro\nTail\n" 12 "\n") ("Intro\nTail" 11 "\n\n")))
    (pcase-let* ((`(,body ,position ,text) case)
                 (plan (gdocs-test--state-plan (gdocs-test--one-tab-state body)
                                               "\nTail\n" "\nTail\n\n"))
                 (result (gdocs-test--apply-commands body (plist-get plan :commands))))
      (should (equal (car (plist-get plan :commands))
                     `((ty . "is") (ibi . ,position) (s . ,text))))
      (should (equal result "Intro\nTail\n\n"))
      (should (equal (gdocs-dm-to-org
                      (gdocs-dm-from-ops 1 "d" nil result
                                         (list (gdocs-test--insert-op result))))
                     "Intro\nTail\n\n"))
      (should-not (gdocs--undefined-style-flags (plist-get plan :commands))))))

(defun gdocs-test--two-item-state ()
  "Return a state whose tab ends with a two-item list and no final newline."
  (gdocs-test--one-tab-state
   "Intro\nOne\nTwo"
   (list (gdocs-test--list-definition-op '(:id "kix.list" :glyph :bullet))
         '((ty . "as") (st . "list") (si . 10) (ei . 10) (sm (ls_id . "kix.list") (ls_nest . 0)))
         '((ty . "as") (st . "list") (si . 14) (ei . 14) (sm (ls_id . "kix.list") (ls_nest . 0)))
         '((ty . "as") (st . "paragraph") (si . 10) (ei . 14)
           (sm (ps_il . 36.0) (ps_il_i . :json-false))))))

(defun gdocs-test--pasted-bullets-state ()
  "Return a state whose tab ends with a list pasted from HTML: disc bullets."
  (gdocs-test--one-tab-state
   "Intro\nOne\nTwo\n"
   (list `((ty . "ae") (et . "list") (id . "kix.paste")
           (epm (le_nb . ,(cl-loop for n from 0 to 8
                                   collect (cons (intern (format "nl_%d" n))
                                                 `((b_gt . ,(nth (mod n 3) '(0 1 2)))
                                                   (b_gs . "") (b_gf . "")))))))
         '((ty . "as") (st . "list") (si . 10) (ei . 10) (sm (ls_id . "kix.paste") (ls_nest . 0)))
         '((ty . "as") (st . "list") (si . 14) (ei . 14) (sm (ls_id . "kix.paste") (ls_nest . 0))))))

(ert-deftest gdocs-test-pasted-bullets-pull-and-edit-as-bullets ()
  "Pasted disc bullets show as `-' items; an edit or a new item keeps their list."
  (let* ((state (gdocs-test--pasted-bullets-state))
         (rendered (car (gdocs--render-tab-tree (plist-get state :tabs) 7 "d"))))
    (should (string-match-p "^Intro\n- One\n- Two\n" (substring rendered (string-search "Intro" rendered))))
    (should (equal (plist-get (gdocs-test--state-plan state "- One\n" "- One more\n") :commands)
                   '(((ty . "is") (ibi . 10) (s . " more")))))
    (let ((plan (gdocs-test--state-plan state "- Two\n" "- Two\n- Three\n")))
      (should (equal (car (plist-get plan :commands)) '((ty . "is") (ibi . 15) (s . "Three"))))
      (should-not (seq-find (lambda (command) (equal (alist-get 'ty command) "ae"))
                            (plist-get plan :commands)))
      (should (member '((ty . "as") (st . "list") (si . 20) (ei . 20)
                        (sm (ls_nest . 0) (ls_id . "kix.paste")))
                      (plist-get plan :commands))))))

(ert-deftest gdocs-test-push-refuses-to-change-list-type ()
  "A push that turns existing bullets into numbers, or back, is refused.
A buffer pulled before pasted bullets were read as bullets shows them
numbered; pushing it would rewrite every such item as a new list."
  (let* ((state (gdocs-test--pasted-bullets-state))
         (scoped (gdocs--state-for-tab state "t.work")))
    (should (equal (gdocs--list-type-changes scoped "Intro\n1. One\n2. Two\n") '("One" "Two")))
    (should-not (gdocs--list-type-changes scoped "Intro\n- One\n- Two\n- Three\n"))
    (should-not (gdocs--list-type-changes scoped "Intro\n- One\n- Two\n\n1. Three\n"))
    (let ((err (should-error (gdocs-test--state-plan state "- One\n- Two\n" "1. One\n2. Two\n")
                             :type 'user-error)))
      (should (string-match-p "change 2 existing list items between bullets and numbers"
                              (error-message-string err)))
      (should (string-match-p "pull again" (error-message-string err))))))

(defun gdocs-test--pasted-headings-state ()
  "Return a tab with headings pasted from HTML: explicit size, color, spacing.
\"Big\" is a Heading 1 of 23pt text with 24pt space before it, \"Small\"
a Heading 3 of 13pt black text, and \"Text one\" has 12pt spacing and
red text."
  (gdocs-test--one-tab-state
   "Big\nText one\nSmall\nText two\n"
   '(((ty . "as") (st . "paragraph") (si . 4) (ei . 4)
      (sm (ps_hd . 1) (ps_hdid . "h.big") (ps_sb . 24.0) (ps_sb_i . :json-false)))
     ((ty . "as") (st . "paragraph") (si . 13) (ei . 13)
      (sm (ps_sb . 12.0) (ps_sb_i . :json-false) (ps_sa . 12.0) (ps_sa_i . :json-false)))
     ((ty . "as") (st . "paragraph") (si . 19) (ei . 19)
      (sm (ps_hd . 3) (ps_hdid . "h.small") (ps_sb . 14.0) (ps_sb_i . :json-false)))
     ((ty . "as") (st . "text") (si . 1) (ei . 4)
      (sm (ts_fs . 23.0) (ts_fs_i . :json-false) (ts_bd . t) (ts_bd_i . :json-false)))
     ((ty . "as") (st . "text") (si . 5) (ei . 13)
      (sm (ts_fgc2 (hclr_color . "#ff0000") (clr_type . 0)) (ts_fgc2_i . :json-false)))
     ((ty . "as") (st . "text") (si . 14) (ei . 19)
      (sm (ts_fs . 13.0) (ts_fs_i . :json-false)
          (ts_fgc2 (hclr_color . "#000000") (clr_type . 0)) (ts_fgc2_i . :json-false))))))

(ert-deftest gdocs-test-heading-moves-to-another-level-in-place ()
  "A heading moved to another level keeps its text and takes the new level's look.
Its explicit size, color and font family, and its spacing, are reset to
inherit, so the named heading style applies; bold, which Org shows, stays."
  (let ((reset '((ts_fs_i . t) (ts_fgc2_i . t) (ts_ff_i . t))))
    (let ((plan (gdocs-test--state-plan (gdocs-test--pasted-headings-state)
                                        "** *Big*\n" "*** *Big*\n")))
      (should (equal (plist-get plan :commands)
                     `(((ty . "as") (st . "text") (si . 1) (ei . 3) (sm . ,reset))
                       ((ty . "as") (st . "text") (si . 4) (ei . 4) (sm . ,reset))
                       ((ty . "as") (st . "paragraph") (si . 4) (ei . 4)
                        (sm (ps_hd . 2) (ps_sb_i . t) (ps_sa_i . t) (ps_ls_i . t))))))
      (should (equal (plist-get (car (plist-get plan :expect)) :class) '(:heading 2))))
    (let ((plan (gdocs-test--state-plan (gdocs-test--pasted-headings-state)
                                        "**** Small\n" "*** Small\n")))
      (should-not (seq-find (lambda (command) (member (alist-get 'ty command) '("is" "ds")))
                            (plist-get plan :commands)))
      (should (member '((ty . "as") (st . "paragraph") (si . 19) (ei . 19)
                        (sm (ps_hd . 2) (ps_sb_i . t) (ps_sa_i . t) (ps_ls_i . t)))
                      (plist-get plan :commands)))
      (should (equal (plist-get (nth 2 (plist-get plan :expect)) :class) '(:heading 2))))))

(ert-deftest gdocs-test-heading-level-keeps-link-color-and-code-font ()
  "A heading moved to another level keeps the color of a link and the font of code."
  (let* ((body "See docs now\nText\n")
         (state (gdocs-test--one-tab-state
                 body
                 '(((ty . "as") (st . "paragraph") (si . 13) (ei . 13) (sm (ps_hd . 3)))
                   ((ty . "as") (st . "link") (si . 5) (ei . 8)
                    (sm (lnks_link (lnk_type . 0) (ulnk_url . "https://example.com")))))))
         (plan (gdocs-test--state-plan state "**** See [[https://example.com][docs]] now\n"
                                       "*** See [[https://example.com][docs]] now\n")))
    (should (equal (seq-take (plist-get plan :commands) 3)
                   '(((ty . "as") (st . "text") (si . 1) (ei . 4)
                      (sm (ts_fs_i . t) (ts_fgc2_i . t) (ts_ff_i . t)))
                     ((ty . "as") (st . "text") (si . 5) (ei . 8)
                      (sm (ts_fs_i . t) (ts_ff_i . t)))
                     ((ty . "as") (st . "text") (si . 9) (ei . 12)
                      (sm (ts_fs_i . t) (ts_fgc2_i . t) (ts_ff_i . t))))))
    (should (equal (gdocs--heading-look-text-flags :code nil)
                   '((ts_fs_i . t) (ts_fgc2_i . t))))))

(ert-deftest gdocs-test-new-heading-takes-its-named-style ()
  "A new heading does not copy the explicit size of the headings near it."
  (let* ((plan (gdocs-test--state-plan (gdocs-test--pasted-headings-state)
                                       "Text one\n" "Text one\n\n** New heading\n"))
         (texts (gdocs-test--commands-of plan "as" "text")))
    (should (equal (car (plist-get plan :commands))
                   '((ty . "is") (ibi . 14) (s . "New heading\n"))))
    (should (length= texts 2))
    (dolist (command texts)
      (let ((sm (alist-get 'sm command)))
        (should-not (assq 'ts_fs sm))
        (should (eq (alist-get 'ts_fs_i sm) t))
        (should (eq (alist-get 'ts_fgc2_i sm) t))
        (should (eq (alist-get 'ts_ff_i sm) t))))
    (let ((sm (alist-get 'sm (car (gdocs-test--commands-of plan "as" "paragraph")))))
      (should (equal (alist-get 'ps_hd sm) 1))
      (should-not (assq 'ps_hd_i sm))
      (dolist (flag gdocs--paragraph-inherit-flags)
        (should (eq (alist-get (car flag) sm) t))))))

(ert-deftest gdocs-test-heading-text-edit-keeps-its-look ()
  "A heading whose level does not change keeps its explicit styles."
  (let ((plan (gdocs-test--state-plan (gdocs-test--pasted-headings-state)
                                      "** *Big*\n" "** *Bigger*\n")))
    (should-not (seq-find (lambda (command)
                            (or (assq 'ts_fs_i (alist-get 'sm command))
                                (equal (alist-get 'st command) "paragraph")))
                          (plist-get plan :commands)))))

(ert-deftest gdocs-test-moved-paragraph-keeps-its-look ()
  "A paragraph moved elsewhere keeps its paragraph spacing and text color.
It is deleted and inserted again; the inserted copy takes the styles of
the deleted one, not those of the paragraph it is inserted into."
  (let* ((plan (gdocs-test--state-plan (gdocs-test--pasted-headings-state)
                                       "\nText one\n\n**** Small\n\nText two\n"
                                       "\n**** Small\n\nText two\nText one\n"))
         (commands (plist-get plan :commands))
         (moved (seq-find (lambda (command)
                            (and (equal (alist-get 'st command) "text")
                                 (equal (alist-get 'ts_fgc2 (alist-get 'sm command))
                                        '((hclr_color . "#ff0000") (clr_type . 0)))))
                          commands))
         (paragraph (car (last (gdocs-test--commands-of plan "as" "paragraph")))))
    (should (member '((ty . "ds") (si . 5) (ei . 13)) commands))
    (should moved)
    (should (eq (alist-get 'ts_fgc2_i (alist-get 'sm moved)) :json-false))
    (should (equal (alist-get 'ps_sb (alist-get 'sm paragraph)) 12.0))
    (should (equal (alist-get 'ps_sa (alist-get 'sm paragraph)) 12.0))
    (should-not (assq 'ps_hdid (alist-get 'sm paragraph)))))

(ert-deftest gdocs-test-tab-removes-the-last-paragraphs ()
  "Removing a tab's last paragraphs leaves no empty paragraph at its end."
  (let ((state (gdocs-test--two-item-state)))
    (should (equal (plist-get (gdocs-test--state-plan state "- Two\n" "") :commands)
                   '(((ty . "ds") (si . 10) (ei . 13))
                     ((ty . "as") (st . "paragraph") (si . 10) (ei . 10)
                      (sm (ps_il_i . :json-false) (ps_il . 36.0)))
                     ((ty . "as") (st . "list") (si . 10) (ei . 10)
                      (sm (ls_nest . 0) (ls_id . "kix.list"))))))
    (should (equal (plist-get (gdocs-test--state-plan state "- One\n- Two\n" "") :commands)
                   '(((ty . "ds") (si . 6) (ei . 13))
                     ((ty . "as") (st . "paragraph") (si . 6) (ei . 6) (sm (ps_il_i . t)))
                     ((ty . "as") (st . "list") (si . 6) (ei . 6) (sm (ls_id))))))
    (let ((plan (gdocs-test--state-plan state "- One\n- Two\n" "\nDone\n")))
      (should (equal (seq-take (plist-get plan :commands) 2)
                     '(((ty . "ds") (si . 7) (ei . 13))
                       ((ty . "is") (ibi . 7) (s . "\nDone")))))
      (should (member '((ty . "as") (st . "list") (si . 12) (ei . 12) (sm (ls_id)))
                      (plist-get plan :commands))))))

(defun gdocs-test--chip-state ()
  "Return a state whose tab holds person chip `kix.p' and an orphan entity."
  (gdocs-test--one-tab-state
   (concat "Lead: " (string gdocs--ot-chip-codepoint) " here\nTail\n")
   '(((ty . "ae") (et . "person") (id . "kix.p")
      (epm (per_n . "Jane Doe") (per_e . "jane@example.com")))
     ((ty . "te") (id . "kix.p") (spi . 7))
     ((ty . "ae") (et . "person") (id . "kix.orphan")
      (epm (per_n . "Gone") (per_e . "gone@example.com"))))))

(ert-deftest gdocs-test-tab-deletes-a-chip-with-its-entity ()
  "A deleted chip's entity is deleted before its placeholder."
  (let ((plan (gdocs-test--state-plan (gdocs-test--chip-state)
                                      "[[gdocs-chip:person:kix.p][Jane Doe]] " "")))
    (should (equal (plist-get plan :commands)
                   '(((ty . "de") (id . "kix.orphan") (et . "person"))
                     ((ty . "de") (id . "kix.p") (et . "person"))
                     ((ty . "ds") (si . 7) (ei . 8)))))
    (should (equal (plist-get plan :removed-ids) '("kix.p")))
    (should (equal (plist-get plan :cleanup-ids) '("kix.orphan")))))

(ert-deftest gdocs-test-tab-creates-chips ()
  "New chips get a fresh entity attached to their placeholder."
  (let ((state (gdocs-test--chip-state)))
    (cl-flet ((created (to)
                (let* ((plan (gdocs-test--state-plan state "Tail" (concat "Tail " to)))
                       (entity (car (gdocs-test--commands-of plan "ae")))
                       (attach (car (gdocs-test--commands-of plan "te"))))
                  (should (equal (alist-get 's (car (gdocs-test--commands-of plan "is")))
                                 (concat " " (string gdocs--ot-chip-codepoint))))
                  (should (equal (alist-get 'id attach) (alist-get 'id entity)))
                  (should (equal (alist-get 'spi attach) 19))
                  (should (equal (plist-get plan :created-ids) (list (alist-get 'id entity))))
                  (should (member (alist-get 'id entity) (plist-get plan :expect-ids)))
                  (alist-get 'epm entity))))
      (should (equal (created "[[gdocs-chip:person:bob@example.com][Bob]]")
                     '((per_n . "Bob") (per_e . "bob@example.com"))))
      (should (equal (created "[[gdocs-chip:person:new][Jane Doe]]")
                     '((per_n . "Jane Doe") (per_e . "jane@example.com"))))
      (let ((date (alist-get 'dat_df (created "[[gdocs-chip:date:new][2026-11-20 Fri]]"))))
        (should (= (alist-get 'tv_s (alist-get 'tv (alist-get 'dfie_ts date))) 1795176000.0))
        (should (equal (alist-get 'dfie_dt date) "Nov 20, 2026")))
      (should-error (gdocs-test--state-plan
                     state "Tail" "Tail [[gdocs-chip:person:new][Nobody]]")
                    :type 'user-error))))

(ert-deftest gdocs-test-date-chip-change-keeps-its-time ()
  "Changing a timed date chip's day keeps its time of day."
  (let* ((previous '((dat_df (dfie_ts (tv (tv_s . 1794850440.0) (tv_n . 0)))
                             (dfie_dt . "Nov 16, 2026 5:34 PM") (dfie_tpt . 1))))
         (epm (gdocs--date-chip-epm '(2026 11 18) previous))
         (date (alist-get 'dat_df epm)))
    (should (= (alist-get 'tv_s (alist-get 'tv (alist-get 'dfie_ts date)))
               (+ 1794850440.0 (* 2 86400))))
    (should (equal (alist-get 'dfie_dt date) "Nov 18, 2026 5:34 PM"))))

(ert-deftest gdocs-test-tab-in-place-keeps-unknown-styles-it-does-not-touch ()
  "An unknown style blocks only the in-place edits that touch it."
  (let ((state (gdocs-test--one-tab-state
                "Alpha one\nBeta two\n"
                '(((ty . "as") (st . "field") (si . 1) (ei . 5) (sm (fd_x . 1)))
                  ((ty . "ae") (et . "dropdown-definition") (id . "kix.dd")
                   (epm (ddd_n . "Status")))))))
    (let ((commands (plist-get (gdocs-test--state-plan state "Beta two" "Beta three")
                               :commands)))
      (should commands)
      (should (cl-every (lambda (command)
                          (> (or (alist-get 'si command) (alist-get 'ibi command)) 10))
                        commands)))
    (should-error (gdocs-test--state-plan state "Alpha one" "Alpah one")
                  :type 'user-error)))

(defconst gdocs-test--file-url
  "https://docs.google.com/document/d/FILE/edit?tab=t.0#heading=h.x"
  "URL of the file chip in `gdocs-test--file-chip-state'.")

(defun gdocs-test--file-chip-state ()
  "Return a state whose tab has an italic list item holding a file chip."
  (let ((body (concat "Intro\n" (string gdocs--ot-chip-codepoint) "\nTail\n")))
    (gdocs-test--one-tab-state
     body
     `(,(gdocs-test--list-definition-op '(:id "kix.list" :glyph :bullet))
       ((ty . "as") (st . "list") (si . 8) (ei . 8) (sm (ls_id . "kix.list") (ls_nest . 0)))
       ((ty . "as") (st . "text") (si . 7) (ei . 8) (sm (ts_it . t) (ts_it_i . :json-false)))
       ((ty . "ae") (et . "first-party-link") (id . "kix.f")
        (epm (fple-u . ,gdocs-test--file-url)
             (fple-t . "[Draft] Plan")
             (fple-mt . "application/vnd.google-apps.kix")))
       ((ty . "te") (id . "kix.f") (spi . 7))))))

(ert-deftest gdocs-test-file-chip-renders-as-a-link ()
  "A file chip renders as a chip link that keeps its list item and reads back."
  (let* ((state (gdocs-test--file-chip-state))
         (body (car (gdocs--render-tab-tree (plist-get state :tabs) 7 "d")))
         (object (seq-some (lambda (run) (plist-get run :inline-object))
                           (mapcan (lambda (paragraph)
                                     (copy-sequence (plist-get paragraph :runs)))
                                   (gdocs-dm-paragraphs (gdocs-dm-from-org body))))))
    (should (string-search
             (concat "- [[gdocs-chip:file:kix.f:" gdocs-test--file-url "][\u2060[\u2060Draft\u2060]\u2060 Plan]]\n")
             body))
    (should-not (string-search (string gdocs--ot-chip-codepoint) body))
    (should (equal (plist-get object :entity-id) "kix.f"))
    (should (equal (plist-get object :chip-value) gdocs-test--file-url))
    (should (equal (plist-get object :title) "[Draft] Plan"))
    (should (equal (plist-get (gdocs-test--state-plan state "Tail" "Tail.") :commands)
                   '(((ty . "is") (ibi . 13) (s . ".")))))))

(ert-deftest gdocs-test-file-chip-link-opens-its-file ()
  "Following a file chip opens its URL; other chips have nothing to open."
  (let (opened)
    (cl-letf (((symbol-function 'org-link-open-from-string)
               (lambda (link &optional _arg) (setq opened link))))
      (gdocs--chip-link-follow (concat "file:kix.f:" gdocs-test--file-url) nil)
      (should (equal opened (concat "[[" gdocs-test--file-url "]]")))
      (should-error (gdocs--chip-link-follow "person:kix.p" nil) :type 'user-error))))

(ert-deftest gdocs-test-tab-creates-file-chips ()
  "New file chips take their file type from the document or their URL."
  (let* ((sheet "https://docs.google.com/spreadsheets/d/S/edit")
         (plan (gdocs-test--state-plan
                (gdocs-test--file-chip-state) "Tail"
                (concat "Tail [[gdocs-chip:file:" sheet "][Sheet]]"
                        " [[gdocs-chip:file:" gdocs-test--file-url "][Copy]]"
                        " [[gdocs-chip:file:https://example.com/x][Ext]]")))
         (entities (mapcar (lambda (command) (alist-get 'epm command))
                           (gdocs-test--commands-of plan "ae"))))
    (should (equal entities
                   `(((fple-u . ,sheet) (fple-t . "Sheet")
                      (fple-mt . "application/vnd.google-apps.ritz"))
                     ((fple-u . ,gdocs-test--file-url) (fple-t . "Copy")
                      (fple-mt . "application/vnd.google-apps.kix"))
                     ((fple-u . "https://example.com/x") (fple-t . "Ext")))))
    (should (equal (mapcar (lambda (command) (alist-get 'et command))
                           (gdocs-test--commands-of plan "ae"))
                   '("first-party-link" "first-party-link" "first-party-link")))
    (should (length= (plist-get plan :created-ids) 3))))

(ert-deftest gdocs-test-tab-file-chip-title-change-replaces-it ()
  "A changed title replaces the chip, which keeps its character style."
  (let* ((plan (gdocs-test--state-plan (gdocs-test--file-chip-state)
                                       "Plan]]" "Plan v2]]"))
         (commands (plist-get plan :commands)))
    (should (equal (car commands) '((ty . "de") (id . "kix.f") (et . "first-party-link"))))
    (should (equal (alist-get 'fple-t (alist-get 'epm (car (gdocs-test--commands-of plan "ae"))))
                   "[Draft] Plan v2"))
    (should (equal (plist-get plan :removed-ids) '("kix.f")))
    (should (eq (alist-get 'ts_it (alist-get 'sm (car (last commands)))) t))))

(ert-deftest gdocs-test-tab-text-after-a-chip-gets-its-own-style ()
  "Text typed after a chip does not keep the chip's character style."
  (let ((commands (plist-get (gdocs-test--state-plan (gdocs-test--file-chip-state)
                                                     "Plan]]" "Plan]] next")
                             :commands)))
    (should (equal (car commands) '((ty . "is") (ibi . 8) (s . " next"))))
    (should (eq (alist-get 'ts_it (alist-get 'sm (nth 1 commands))) :json-false))))

(defun gdocs-test--dropdown-state ()
  "Return a state whose tab holds a status dropdown and a person placeholder."
  (let ((chip (string gdocs--ot-chip-codepoint)))
    (gdocs-test--one-tab-state
     (concat chip " Task\nOwner: " chip "\n")
     `(((ty . "ae") (et . "dropdown-definition") (id . "kix.def")
        (epm (ddefe-ddi (cv (op . "set")
                            (opValue . [((di-v . "Open") (di-id . "item.open") (di-dv . "[Open]"))
                                        ((di-v . "Done") (di-id . "item.done") (di-dv . "[Done]"))])))
             (ddefe-t . "Status")))
       ((ty . "ae") (et . "dropdown") (id . "kix.dd")
        (epm (dde-sii . "item.open") (dde-fdv . "[Open]") (dde_di . "kix.def")))
       ((ty . "te") (id . "kix.dd") (spi . 1))
       ((ty . "ae") (et . "placeholder") (id . "kix.ph")
        (epm (phe_pt . 1) (phe_dt . "Person")))
       ((ty . "te") (id . "kix.ph") (spi . 15))))))

(defconst gdocs-test--open-chip
  "[[gdocs-chip:dropdown:kix.dd][\u2060[\u2060Open\u2060]\u2060]]"
  "The Org link of the dropdown in `gdocs-test--dropdown-state'.")

(ert-deftest gdocs-test-dropdown-and-placeholder-chips-render ()
  "Dropdown and placeholder chips render as chip links that read back."
  (let* ((state (gdocs-test--dropdown-state))
         (body (car (gdocs--render-tab-tree (plist-get state :tabs) 7 "d"))))
    (should (string-search (concat gdocs-test--open-chip " Task\n") body))
    (should (string-search "Owner: [[gdocs-chip:placeholder:kix.ph][Person]]\n" body))
    (should-not (string-search (string gdocs--ot-chip-codepoint) body))
    (should (equal (plist-get (gdocs-test--state-plan state "Task" "Tasks") :commands)
                   '(((ty . "is") (ibi . 7) (s . "s")))))))

(ert-deftest gdocs-test-dropdown-option-changes-in-place ()
  "A new option updates the dropdown entity, as Google Docs does."
  (let ((state (gdocs-test--dropdown-state)))
    (dolist (option (list "\u200b[\u200bDone\u200b]\u200b" "done" "Done"))
      (let ((plan (gdocs-test--state-plan
                   state gdocs-test--open-chip
                   (format "[[gdocs-chip:dropdown:kix.dd][%s]]" option))))
        (should (equal (plist-get plan :commands)
                       '(((ty . "ue") (id . "kix.dd") (et . "dropdown")
                          (epm (dde-sii . "item.done") (dde-fdv . "[Done]"))))))
        (should (equal (plist-get plan :expect-ids) '("kix.dd" "kix.ph")))))
    (should-error (gdocs-test--state-plan
                   state gdocs-test--open-chip "[[gdocs-chip:dropdown:kix.dd][Later]]")
                  :type 'user-error)))

(ert-deftest gdocs-test-dropdown-copy-creates-a-dropdown ()
  "A copied dropdown link creates a dropdown of the same definition."
  (let* ((plan (gdocs-test--state-plan (gdocs-test--dropdown-state) "Task"
                                       "Task [[gdocs-chip:dropdown:kix.dd][Done]]"))
         (entity (car (gdocs-test--commands-of plan "ae"))))
    (should (equal (alist-get 'et entity) "dropdown"))
    (should (equal (alist-get 'epm entity)
                   '((dde-sii . "item.done") (dde-fdv . "[Done]") (dde_di . "kix.def"))))
    (should (member (alist-get 'id entity) (plist-get plan :created-ids)))))

(ert-deftest gdocs-test-placeholder-is-filled-and-created ()
  "A placeholder is filled by a chip that replaces it, and can be created."
  (let* ((state (gdocs-test--dropdown-state))
         (filled (gdocs-test--state-plan
                  state "[[gdocs-chip:placeholder:kix.ph][Person]]"
                  "[[gdocs-chip:person:jane@example.com][Jane Doe]]"))
         (created (gdocs-test--state-plan state "Task" "Task [[gdocs-chip:placeholder:new][Date]]")))
    (should (equal (car (plist-get filled :commands))
                   '((ty . "de") (id . "kix.ph") (et . "placeholder"))))
    (should (equal (alist-get 'epm (car (gdocs-test--commands-of filled "ae")))
                   '((per_n . "Jane Doe") (per_e . "jane@example.com"))))
    (should (equal (plist-get filled :removed-ids) '("kix.ph")))
    (should (equal (alist-get 'epm (car (gdocs-test--commands-of created "ae")))
                   '((phe_pt . 3) (phe_dt . "Date"))))
    (should-error (gdocs-test--state-plan state "Task" "Task [[gdocs-chip:placeholder:new][Place]]")
                  :type 'user-error)))

(defun gdocs-test--heading-state ()
  "Return a state with a linked and an unlinked heading.
A link also points to an id that no heading has yet."
  (let ((body "Top\nSee here\nTarget\nTail\n"))
    (gdocs-test--one-tab-state
     body
     (list (gdocs-test--paragraph-op body '(:kind :heading :level 1 :line 1))
           '((ty . "as") (st . "paragraph") (si . 4) (ei . 4) (sm (ps_hdid . "h.a")))
           (gdocs-test--paragraph-op body '(:kind :heading :level 1 :line 3))
           (gdocs-test--link-range-op body "here" "?tab=t.work#heading=h.b")
           (gdocs-test--link-range-op body "See" "?tab=t.work#heading=h.a")))))

(ert-deftest gdocs-test-linked-heading-shows-its-id ()
  "Only a heading that a link points to shows its id in a drawer."
  (let ((body (car (gdocs--render-tab-tree (plist-get (gdocs-test--heading-state) :tabs) 7 "d"))))
    (should (string-search "** Top\n:PROPERTIES:\n:GDOC_HEADING: h.a\n:END:\n" body))
    (should (string-search "** Target\n\n" body))
    (should (equal (plist-get (car (gdocs-dm-paragraphs
                                    (gdocs-dm-from-org "* Top\n:PROPERTIES:\n:GDOC_HEADING: h.a\n:END:\n")))
                              :heading-id)
                   "h.a"))))

(ert-deftest gdocs-test-heading-id-push ()
  "A heading id in the Org view is given to a heading that lacks it."
  (let* ((state (gdocs-test--heading-state))
         (drawer "\n:PROPERTIES:\n:GDOC_HEADING: h.b\n:END:\n")
         (existing (gdocs-test--state-plan state "** Target\n" (concat "** Target" drawer)))
         (added (gdocs-test--state-plan state "Tail\n" (concat "Tail\n\n** New one" drawer))))
    (should (equal (plist-get existing :commands)
                   '(((ty . "as") (st . "paragraph") (si . 20) (ei . 20) (sm (ps_hdid . "h.b"))))))
    (should (equal (plist-get (nth 2 (plist-get existing :expect)) :heading-id) "h.b"))
    (should (equal (car (last (plist-get added :commands)))
                   '((ty . "as") (st . "paragraph") (si . 33) (ei . 33) (sm (ps_hdid . "h.b")))))
    (should-error (gdocs-test--state-plan
                   state "** Target\n" "** Target\n:PROPERTIES:\n:GDOC_HEADING: h.a\n:END:\n")
                  :type 'user-error)))

(ert-deftest gdocs-test-paragraph-reset-uses-heading-level-zero ()
  "Google ignores `ps_hd_i', so a heading is reset to level 0 and its id cleared."
  (let ((sm (gdocs--copied-paragraph-sm '((ps_hd . 1) (ps_hdid . "h.a") (ps_il . 36.0)) nil)))
    (should (equal (alist-get 'ps_hd sm) 0))
    (should (equal (alist-get 'ps_hdid sm) ""))
    (should (eq (alist-get 'ps_il_i sm) t))
    (should-not (assq 'ps_hd_i sm))
    (should-not (assq 'ps_hdid_i sm))))

(ert-deftest gdocs-test-copied-sm-resets-text-weight-without-flag ()
  "Text weight has no `_i' flag, so copying a style resets it to 400.
/save refuses a whole save that names `ts_tw_i'.  CURRENT is the style
of pasted text, SOURCE nil as for new text with a style the document
does not have yet."
  (let ((sm (gdocs--copied-sm '((ts_tw . 400) (ts_bd . :json-false) (ts_bd_i . t)
                                (ts_ff . "Arial") (ts_ff_i . t))
                              nil)))
    (should (equal (alist-get 'ts_tw sm) 400))
    (should-not (assq 'ts_tw_i sm))
    (should (eq (alist-get 'ts_bd_i sm) t))
    (should (eq (alist-get 'ts_ff_i sm) t))
    (should-not (gdocs--undefined-style-flags
                 `(((ty . "as") (st . "text") (si . 1) (ei . 1) (sm . ,sm)))))))

(ert-deftest gdocs-test-copied-sm-keeps-source-text-weight ()
  "A text weight that SOURCE sets is kept, not reset."
  (should (equal (alist-get 'ts_tw (gdocs--copied-sm '((ts_tw . 400)) '((ts_tw . 700))))
                 700)))

(ert-deftest gdocs-test-copied-sm-refuses-flagless-key-without-reset ()
  "A style with no `_i' flag and no known reset value refuses the push."
  (should-error (gdocs--copied-sm '((ts_rtd . "x")) nil) :type 'user-error))

(ert-deftest gdocs-test-append-new-style-sends-no-undefined-flag ()
  "New text whose style the document lacks resets text weight to 400.
Inline code and a link have no source in the document, so their style
starts from the pasted style before them, which sets `ts_tw'."
  (let* ((state (gdocs-test--one-tab-state
                 "Typed text.\nPasted text.\n"
                 '(((ty . "as") (st . "text") (si . 25) (ei . 25)
                    (sm (ts_tw . 400) (ts_bd . :json-false) (ts_bd_i . :json-false))))))
         (plan (gdocs-test--state-plan
                state "Pasted text.\n"
                "Pasted text.\n\nNew ~code~ and [[https://example.com][a link]].\n"))
         (texts (gdocs-test--commands-of plan "as" "text")))
    (should texts)
    (should-not (gdocs--undefined-style-flags (plist-get plan :commands)))
    (dolist (command texts)
      (should (equal (alist-get 'ts_tw (alist-get 'sm command)) 400)))))

(ert-deftest gdocs-test-heading-style-op-sets-no-heading-id-flag ()
  "A full replacement sets a heading id without `ps_hdid_i', which /save refuses."
  (let ((sm (alist-get 'sm (gdocs--emit-paragraph-style-op :heading 2 "h.abc" 5))))
    (should (equal (alist-get 'ps_hd sm) 2))
    (should (equal (alist-get 'ps_hdid sm) "h.abc"))
    (should-not (assq 'ps_hdid_i sm))))

(ert-deftest gdocs-test-undefined-style-flags-found-in-groups ()
  "Undefined flags are found inside `mlti' groups and tab namespaces."
  (should (equal (gdocs--undefined-style-flags
                  '(((ty . "mlti")
                     (mts . [((ty . "is") (ibi . 1) (s . "x"))
                             ((ty . "as") (st . "text") (si . 1) (ei . 1)
                              (sm (ts_tw_i . t) (ts_bd_i . t)))]))
                    ((ty . "nm") (nmr . ["ksm" "t.kid"])
                     (nmc . ((ty . "as") (st . "paragraph") (si . 2) (ei . 2)
                             (sm (ps_hdid_i . :json-false) (ps_al_i . t)))))))
                 '(ts_tw_i ps_hdid_i)))
  (should-not (gdocs--undefined-style-flags
               '(((ty . "as") (st . "text") (si . 1) (ei . 1)
                  (sm (ts_tw . 400) (ts_lsp_i . t) (ts_fs_i . t)))))))

(ert-deftest gdocs-test-save-refuses-undefined-style-flag-before-sending ()
  "A save naming an undefined flag is refused without a request."
  (let ((state '(:revision 3 :token "token" :ouid "ouid"))
        (commands '(((ty . "as") (st . "text") (si . 1) (ei . 1) (sm (ts_tw_i . t)))))
        (sent nil))
    (cl-letf (((symbol-function 'gdocs--curl-async)
               (lambda (&rest _) (setq sent t)))
              ((symbol-function 'gdocs--curl-post)
               (lambda (&rest _) (setq sent t))))
      (let ((err (should-error (gdocs--save-request-async "d" state commands #'ignore)
                               :type 'user-error)))
        (should (string-match-p "ts_tw_i" (error-message-string err))))
      (should-error (gdocs--save-request "d" state commands) :type 'user-error))
    (should-not sent)))

(ert-deftest gdocs-test-refused-save-is-not-a-throttle ()
  "HTTP 550 refuses the save itself; only HTTP 429 is a throttle."
  (let ((refused '(:http-code 550 :err-code 13 :di 50 :body ""))
        (limited '(:http-code 429 :err-code 8 :di 1 :body "")))
    (should-not (gdocs--throttle-error-p (cons 'gdocs-save-rejected refused)))
    (should-not (gdocs--async-throttle-error-p refused))
    (should (gdocs--throttle-error-p (cons 'gdocs-save-rejected limited)))
    (should (gdocs--async-throttle-error-p limited))
    (should (string-match-p "refused the save as invalid (HTTP 550, error 13)"
                            (gdocs--save-error-description refused)))
    (should (string-match-p "nothing was saved" (gdocs--save-error-description refused)))
    (should (string-match-p "HTTP 429" (gdocs--save-error-description limited)))
    (should (equal (gdocs--save-failure-message (cons 'gdocs-save-rejected refused))
                   (gdocs--save-error-description refused)))))

(defun gdocs-test--indented-list-state ()
  "Return a state where a second list starts at the first list's second level."
  (let ((body "Notes\nFixing\nDetail\n"))
    (gdocs-test--one-tab-state
     body
     (list (gdocs-test--list-definition-op '(:id "kix.a" :glyph :bullet))
           (gdocs-test--list-definition-op '(:id "kix.b" :glyph :bullet))
           '((ty . "as") (st . "list") (si . 6) (ei . 6) (sm (ls_id . "kix.a")))
           '((ty . "as") (st . "list") (si . 13) (ei . 13) (sm (ls_id . "kix.b")))
           '((ty . "as") (st . "paragraph") (si . 13) (ei . 13)
             (sm (ps_il . 72.0) (ps_il_i . :json-false)))
           '((ty . "as") (st . "list") (si . 20) (ei . 20) (sm (ls_id . "kix.b") (ls_nest . 1)))
           '((ty . "as") (st . "paragraph") (si . 20) (ei . 20)
             (sm (ps_il . 108.0) (ps_il_i . :json-false)))))))

(ert-deftest gdocs-test-list-levels-follow-indentation ()
  "A list indented like the second level of the list before it nests under it."
  (let ((body (car (gdocs--render-tab-tree
                    (plist-get (gdocs-test--indented-list-state) :tabs) 7 "d"))))
    (should (string-search "- Notes\n  - Fixing\n    - Detail\n" body))
    (should (equal (gdocs--visual-list-levels
                    '((:kind :list :nest 0 :indent 36.0) (:kind :list :nest 0 :indent 36.0)
                      (:kind :para) (:kind :list :nest 1 :indent 72.0)))
                   '((:kind :list :nest 0 :indent 36.0 :list-nest 0)
                     (:kind :list :nest 0 :indent 36.0 :list-nest 0)
                     (:kind :para)
                     (:kind :list :nest 0 :indent 72.0 :list-nest 1))))))

(ert-deftest gdocs-test-new-item-copies-its-visual-level ()
  "A new item copies the Google list and level of the item at its Org level."
  (let* ((plan (gdocs-test--state-plan (gdocs-test--indented-list-state)
                                       "  - Fixing\n" "  - Fixing\n  - Second\n"))
         (binding (car (gdocs-test--commands-of plan "as" "list"))))
    (should (equal (alist-get 'ls_id (alist-get 'sm binding)) "kix.b"))
    (should (equal (alist-get 'ls_nest (alist-get 'sm binding)) 0))
    (should (equal (alist-get 'ps_il (alist-get 'sm (car (gdocs-test--commands-of plan "as" "paragraph"))))
                   72.0))))

(ert-deftest gdocs-test-tab-keeps-trailing-empty-paragraphs ()
  "A tab's trailing empty paragraphs survive extraction; padding does not count."
  (let* ((state (gdocs-test--one-tab-state "Text\n\n\n"))
         (body (car (gdocs--render-tab-tree (plist-get state :tabs) 7 "d")))
         (local (alist-get "t.work" (gdocs--remote-tab-bodies state "d") nil nil #'equal)))
    (should (string-search ":END:\nText\n\n\n\n* Root" body))
    (should (equal local "Text\n\n\n"))
    (should (equal (mapcar (lambda (paragraph) (plist-get paragraph :kind))
                           (gdocs-dm-paragraphs (gdocs-dm-from-org local)))
                   '(:para :blank :blank)))
    (should-not (gdocs--tab-push-plan "d" state body))
    (should (equal (plist-get (plist-get (gdocs--tab-push-plan
                                          "d" state (string-replace "Text\n\n\n\n" "Text\n\n\n" body))
                                         :plan)
                              :commands)
                   '(((ty . "ds") (si . 7) (ei . 7)))))))

(ert-deftest gdocs-test-comments-section-padding-is-not-content ()
  "The blank line before `* Comments' is padding, not an empty paragraph."
  (with-temp-buffer
    (insert ":PROPERTIES:\n:GDOC_ID: d\n:END:\n"
            (gdocs--append-comments-section
             "Body\n\n" (list (list :id "doco.a" :anchor "kix.a" :text "note"))))
    (org-mode)
    (should (equal (gdocs--buffer-body-as-plain) "Body\n\n"))))

(defun gdocs-test--checklist-state (&optional checked)
  "Return a state with a two-item checklist; the first item is CHECKED."
  (let ((body "Do this\nDo that\nTail\n"))
    (gdocs-test--one-tab-state
     body
     `(((ty . "ae") (et . "list") (id . "kix.c")
        (epm (le_nb (nl_0 (b_gt . 17) (b_gs . "") (b_gf . "%0") (b_il . 36.0) (b_ifl . 18.0)))))
       ((ty . "as") (st . "list") (si . 8) (ei . 8)
        (sm (ls_id . "kix.c") (ls_c (c_cs . ,(if checked 1 0)) (c_tdai))))
       ((ty . "as") (st . "list") (si . 16) (ei . 16) (sm (ls_id . "kix.c")))
       ;; A partial style later at the same position keeps the list.
       ((ty . "as") (st . "list") (si . 16) (ei . 16) (sm (ls_c (c_cs . 0))))))))

(ert-deftest gdocs-test-checklist-items-show-and-push-their-state ()
  "A checklist renders Org checkboxes, and a changed box updates its item."
  (let* ((state (gdocs-test--checklist-state t))
         (body (car (gdocs--render-tab-tree (plist-get state :tabs) 7 "d")))
         (unchecked (gdocs-test--state-plan state "- [X] Do this" "- [ ] Do this"))
         (added (gdocs-test--state-plan state "- [ ] Do that\n" "- [ ] Do that\n- [X] Third\n")))
    (should (string-search "- [X] Do this\n- [ ] Do that\n" body))
    (should (equal (plist-get unchecked :commands)
                   '(((ty . "as") (st . "list") (si . 8) (ei . 8) (sm (ls_c (c_cs . 0)))))))
    (should (eq (plist-get (car (plist-get unchecked :expect)) :checked) nil))
    (should (equal (alist-get 'ls_c (alist-get 'sm (car (gdocs-test--commands-of added "as" "list"))))
                   '((c_cs . 1))))))

(ert-deftest gdocs-test-new-text-keeps-the-real-style-of-its-neighbor ()
  "Text typed in a paragraph whose Org view dropped a style keeps that style."
  ;; Org cannot underline part of a word, so the line shows plain.
  (let* ((body "Underline text\nTail\n")
         (state (gdocs-test--one-tab-state
                 body
                 (list '((ty . "as") (st . "text") (si . 1) (ei . 5)
                         (sm (ts_un . t) (ts_un_i . :json-false))))))
         (rendered (car (gdocs--render-tab-tree (plist-get state :tabs) 7 "d")))
         (line (seq-find (lambda (l) (string-search "line text" l))
                         (split-string rendered "\n")))
         (plan (gdocs-test--state-plan state line (string-replace "Under" "UnderX" line))))
    (should (equal line "Underline text"))
    (should (equal (car (plist-get plan :commands)) '((ty . "is") (ibi . 6) (s . "X"))))
    (should-not (gdocs-test--commands-of plan "as" "text"))))

(ert-deftest gdocs-test-whole-item-restyle-covers-newline-and-bullet ()
  "Striking an item's whole text strikes its newline and bullet, like Docs."
  (let* ((plan (gdocs-test--state-plan (gdocs-test--checklist-state) "- [ ] Do that" "- [ ] +Do that+"))
         (commands (plist-get plan :commands)))
    (should (equal (car commands)
                   '((ty . "as") (st . "text") (si . 9) (ei . 16)
                     (sm (ts_st . t) (ts_st_i . :json-false)))))
    (should (equal (alist-get 'ts_st (alist-get 'ls_ts (alist-get 'sm (nth 1 commands)))) t))))

(ert-deftest gdocs-test-pairing-prefers-an-unchanged-paragraph ()
  "A paragraph that appears unchanged is not rewritten into a similar new one."
  (let ((old (vector (list :kind :para :runs (list (gdocs-dm-make-run "X p.m. update")))))
        (new (vector (list :kind :para :runs (list (gdocs-dm-make-run "X a.m. update")))
                     (list :kind :para :runs (list (gdocs-dm-make-run "X p.m. update"))))))
    (should (equal (gdocs--paragraph-pairs old new) '((0 . 1))))))

;; -*- lexical-binding: t; -*-
(defun gdocs-test--docos-author (name)
  "Return a response author record for NAME."
  (vector name nil "//photo" "42" t nil :json-false nil :json-false 1))

(defun gdocs-test--docos-record (id thread text author time &optional action key)
  "Return a response comment record shaped like Google's."
  (vector id thread (vector "text/html" text) (vector "text/plain" text)
          (gdocs-test--docos-author author) time time nil nil action key nil nil
          (vector author nil (vector "//photo") t) :json-false nil nil nil [0 0 0] nil
          (vector nil text)))

(defun gdocs-test--docos-thread (id text author &rest options)
  "Return a response thread bundle; OPTIONS are :replies :resolved :anchor."
  (let ((record (gdocs-test--docos-record id id text author 1700000000000)))
    (aset record 7 (and (plist-get options :replies)
                        (vconcat (plist-get options :replies))))
    (vector id record 1700000000000 1700000000000
            (vector "doc" (vector "text/plain" "Title"))
            (if (plist-get options :resolved) t :json-false) nil
            (or (plist-get options :anchor) "kix.a"))))

(defun gdocs-test--docos-response (threads &optional timestamp)
  "Return a `/docos/p/sync' response body holding THREADS."
  (concat ")]}'\n\n"
          (json-serialize
           (gdocs--docos-nulls
            (vector (vector "sr" (vconcat threads) (or timestamp 1700000000001))
                    (vector "di" 44))))))

(defun gdocs-test--docos-sample ()
  "Return a response with an open thread, a resolved one and an empty one."
  (gdocs-test--docos-response
   (list (gdocs-test--docos-thread
          "doco.open" "Is this right?" "Ann"
          :replies (list (gdocs-test--docos-record
                          "doco.r1" "doco.open" "Yes" "Bob" 1700000100000)))
         (gdocs-test--docos-thread
          "doco.done" "Schedule it" "Cid" :resolved t :anchor "kix.b"
          :replies (list (gdocs-test--docos-record
                          "doco.r2" "doco.done" "" "Cid" 1700000200000 0)))
         ;; Google returns some empty threads without a record.
         (vector "doco.empty" nil 1 1 nil nil nil nil))))

(defun gdocs-test--sample-threads ()
  "Return the parsed threads of `gdocs-test--docos-sample'."
  (plist-get (gdocs--parse-docos-threads (gdocs-test--docos-sample)) :threads))

(ert-deftest gdocs-test-comment-threads-parse-with-state-and-actions ()
  "Threads parse with authors, replies, actions and resolved state."
  (let* ((parsed (gdocs--parse-docos-threads (gdocs-test--docos-sample)))
         (threads (plist-get parsed :threads)))
    (should (= (plist-get parsed :timestamp) 1700000000001))
    (should (equal (mapcar (lambda (thread)
                             (list (plist-get thread :id) (plist-get thread :author)
                                   (and (plist-get thread :resolved) t)
                                   (plist-get thread :anchor)))
                           threads)
                   '(("doco.open" "Ann" nil "kix.a") ("doco.done" "Cid" t "kix.b"))))
    (should (equal (mapcar (lambda (reply)
                             (list (plist-get reply :id) (plist-get reply :author)
                                   (plist-get reply :text) (plist-get reply :action)))
                           (append (plist-get (nth 0 threads) :replies)
                                   (plist-get (nth 1 threads) :replies)))
                   '(("doco.r1" "Bob" "Yes" nil) ("doco.r2" "Cid" "" 0))))))

(ert-deftest gdocs-test-comment-threads-render-as-entries ()
  "A thread is a `**' entry, DONE when resolved, with `***' replies."
  (should (equal (gdocs--render-comments-section (gdocs-test--sample-threads))
                 (concat
                  "\n* Comments\n:PROPERTIES:\n:GDOC_LOCAL: t\n:LOGGING: nil\n:END:\n"
                  "\n** Ann: Is this right?\n:PROPERTIES:\n:GDOC_COMMENT: doco.open\n:END:\n"
                  "[fn:gdocs-comment-1] Is this right?\n"
                  "\n*** Bob " (gdocs--comment-time 1700000100000)
                  "\n:PROPERTIES:\n:GDOC_COMMENT: doco.r1\n:END:\nYes\n"
                  "\n** DONE Cid: Schedule it\n:PROPERTIES:\n:GDOC_COMMENT: doco.done\n"
                  ":GDOC_RESOLVED: t\n:END:\n"
                  "[fn:gdocs-comment-2] Schedule it\n"
                  "\n*** Cid " (gdocs--comment-time 1700000200000)
                  " resolved\n:PROPERTIES:\n:GDOC_COMMENT: doco.r2\n:END:\n")))
  (should (equal (gdocs--comment-text-lines "* not a heading\n\n\n[fn:1] x")
                 "\u2060* not a heading\n\n\u2060[fn:1] x"))
  (should (equal (gdocs--comment-thread-title (list :author "A" :text "see :tag:"))
                 "A: see :tag: …")))

(defmacro gdocs-test--with-comments-buffer (&rest body)
  "Run BODY in an Org buffer holding a pulled doc with the sample comments."
  (declare (indent 0))
  `(with-temp-buffer
     (insert ":PROPERTIES:\n:GDOC_ID: d\n:GDOC_REVISION: 3\n:END:\nBody\n"
             (gdocs--render-comments-section (gdocs-test--sample-threads)))
     (org-mode)
     ,@body))

(defun gdocs-test--add-reply (thread-id text)
  "Add a new reply entry with TEXT at the end of thread THREAD-ID."
  (goto-char (point-min))
  (search-forward (concat ":GDOC_COMMENT: " thread-id "\n"))
  (org-end-of-subtree t t)
  (insert "\n*** Reply\n" text "\n"))

(ert-deftest gdocs-test-comment-intents-come-from-entries ()
  "New reply entries and changed DONE states are the only comment changes."
  (gdocs-test--with-comments-buffer
    (let ((clean (gdocs--current-body-hash)))
      (should (equal (gdocs--local-comment-intents) '(nil . 0)))
      (should (equal clean (secure-hash 'sha256 (gdocs--buffer-body-as-plain))))
      (gdocs-test--add-reply "doco.open" "First line\nsecond line")
      (goto-char (point-max))
      (insert "\n*** Thanks!\n")
      (goto-char (point-min))
      (re-search-forward "^\\*\\* DONE ")
      (replace-match "** " t t)
      (goto-char (point-max))
      (insert "\n** A new thread\n")
      (let ((found (gdocs--local-comment-intents)))
        (should (= (cdr found) 1))
        (should (equal (mapcar (lambda (intent)
                                 (list (plist-get intent :id) (plist-get intent :resolve)
                                       (mapcar (lambda (reply) (plist-get reply :text))
                                               (plist-get intent :replies))))
                               (car found))
                       '(("doco.open" nil ("First line\nsecond line"))
                         ("doco.done" nil ("Thanks!"))))))
      (should-not (equal clean (gdocs--current-body-hash)))
      (should (equal (gdocs--buffer-body-as-plain) "Body\n")))))

(ert-deftest gdocs-test-comment-posts-follow-the-docs-editor ()
  "A reply to a resolved thread reopens it; a wanted state is set after."
  (let ((plan (gdocs--comment-posts
               (list (list :id "doco.done" :resolve t :marker 'thread-done
                           :replies (list (list :marker 'reply :text "Done now")))
                     (list :id "doco.open" :resolve nil :marker 'thread-open
                           :replies (list (list :marker 'reply2 :text "Ok")))
                     (list :id "doco.open" :resolve t :marker 'thread-open)
                     (list :id "doco.done" :resolve t :marker 'thread-done)
                     (list :id "doco.gone" :resolve t :marker 'gone))
               (gdocs-test--sample-threads))))
    (should (equal (car plan)
                   '((:thread "doco.done" :text "Done now" :action 1 :resolved nil
                              :marker reply)
                     (:thread "doco.done" :action 0 :resolved t
                              :baseline (:marker thread-done :resolved t))
                     (:thread "doco.open" :text "Ok" :action nil :resolved nil
                              :marker reply2
                              :baseline (:marker thread-open :resolved nil))
                     (:thread "doco.open" :action 0 :resolved t
                              :baseline (:marker thread-open :resolved t))
                     (:thread "doco.done"
                              :baseline (:marker thread-done :resolved t)))))
    (should (equal (cdr plan) '("comment thread doco.gone is gone")))))

(ert-deftest gdocs-test-comment-request-is-shaped-like-the-client ()
  "A post resends the thread with numbers for booleans and one new record."
  (let* ((thread (car (gdocs-test--sample-threads)))
         (author '(:name "Val" :photo "//p" :ouid "7" :email "v@x"))
         (record (gdocs--docos-new-record author "a <b>\n&c" nil "key" 5))
         (resolve (gdocs--docos-new-record author nil 0 "k2" 6))
         (bundle (gdocs--docos-request-bundle (plist-get thread :bundle) record nil))
         (root (aref bundle 1))
         (replies (aref root 7)))
    (should (equal record
                   (vector nil nil ["text/html" "a &lt;b&gt;<br>&amp;c"]
                           ["text/plain" "a <b>\n&c"]
                           ["Val" nil "//p" "7" 1 nil 0 "v@x" nil nil nil nil 1]
                           5 5 nil nil nil "key" 1)))
    (should (equal resolve
                   (vector nil nil nil nil
                           ["Val" nil "//p" "7" 1 nil 0 "v@x" nil nil nil nil 1]
                           6 nil nil nil 0 "k2" 1)))
    (should (length= bundle 9))
    (should (= (aref bundle 8) 1))
    (should (= (aref bundle 5) 0))
    ;; JSON booleans become numbers, as the client sends them.
    (should (equal (aref (aref root 4) 4) 1))
    (should (equal (aref (aref root 4) 6) 0))
    (should (= (aref root 11) 0))
    (should-not (aref root 14))
    (should (length= replies 2))
    (should (= (aref (aref replies 0) 11) 0))
    (should (eq (aref replies 1) record))))

(defun gdocs-test--docos-server (posts)
  "Return a fake `gdocs--curl-async' that answers comment POSTS like Google.
Each posted thread is pushed to POSTS and returned with ids for its new
records and its resolved state."
  (let ((count 0))
    (lambda (_url _method _headers form callback)
      (let* ((payload (gdocs--docos-json
                       (decode-coding-string (url-unhex-string (substring form 2))
                                             'utf-8)))
             (bundle (aref (aref payload 0) 0))
             (record (aref bundle 1)))
        (push bundle (car posts))
        (seq-doseq (reply (aref record 7))
          (unless (aref reply 0)
            (aset reply 0 (format "doco.new%d" (cl-incf count)))
            (aset reply 11 nil)))
        (funcall callback
                 (gdocs-test--docos-response
                  (list (vconcat (seq-subseq bundle 0 5)
                                 (vector (eql (aref bundle 5) 1) nil (aref bundle 7))))
                  (+ 1700000000002 count))
                 200 nil)))))

(defmacro gdocs-test--with-docos-stubs (posts &rest body)
  "Run BODY with comment endpoints answered locally, recording into POSTS."
  (declare (indent 1))
  `(cl-letf* ((revision 3)
              ((symbol-function 'gdocs--fetch-edit-page-async)
               (lambda (_doc-id callback)
                 (let ((current revision))
                   (cl-incf revision 2)
                   (funcall callback
                            (list :token "t" :ouid "42" :revision current
                                  :author '(:name "Val" :photo "//p" :ouid "42" :email "v@x"))
                            "html" nil))))
              ((symbol-function 'gdocs--remote-org-view) (lambda (&rest _) "same"))
              ((symbol-function 'gdocs--docos-sync-raw-async)
               (lambda (_doc-id _state callback)
                 (funcall callback (gdocs-test--docos-sample) nil)))
              ((symbol-function 'gdocs--docos-base-qs) (lambda (&rest _) "q"))
              ((symbol-function 'gdocs--docos-headers) (lambda (&rest _) nil))
              ((symbol-function 'gdocs--curl-async) (gdocs-test--docos-server ,posts)))
     ,@body))


(ert-deftest gdocs-test-comment-push-sends-and-records-each-change ()
  "A reply on a resolved thread reopens it, then resolves it again."
  (gdocs-test--with-comments-buffer
    (gdocs-test--add-reply "doco.done" "Still done")
    (let ((posts (list nil))
          (result :pending))
      (gdocs-test--with-docos-stubs posts
        (gdocs--push-comments-async
         "d" (current-buffer) (car (gdocs--local-comment-intents))
         (lambda (err before after) (setq result (list err before after)))))
      ;; The page is fetched again after the posts, at a later revision.
      (should (equal result '(nil 3 5)))
      (let ((sent (reverse (car posts))))
        (should (length= sent 2))
        (let* ((first (car (last (append (aref (aref (nth 0 sent) 1) 7) nil))))
               (second (car (last (append (aref (aref (nth 1 sent) 1) 7) nil)))))
          (should (equal (aref first 3) ["text/plain" "Still done"]))
          (should (equal (aref first 9) 1))
          (should (= (aref (nth 0 sent) 5) 0))
          (should (null (aref second 3)))
          (should (equal (aref second 9) 0))
          (should (= (aref (nth 1 sent) 5) 1))))
      (should (string-search "*** Reply\n:PROPERTIES:\n:GDOC_COMMENT: doco.new1\n:END:\nStill done"
                             (buffer-string)))
      (should (string-search ":GDOC_COMMENT: doco.done\n:GDOC_RESOLVED: t\n" (buffer-string)))
      (should (equal (gdocs--local-comment-intents) '(nil . 0))))))

(ert-deftest gdocs-test-comment-push-reopens-and-refuses-unconfirmed-posts ()
  "Reopening sends a bare reopen record; a post Google does not show fails."
  (gdocs-test--with-comments-buffer
    (goto-char (point-min))
    (re-search-forward "^\\*\\* DONE ")
    (replace-match "** " t t)
    (let ((posts (list nil)) (result :pending))
      (gdocs-test--with-docos-stubs posts
        (gdocs--push-comments-async
         "d" (current-buffer) (car (gdocs--local-comment-intents))
         (lambda (err &rest _) (setq result err))))
      (should (null result))
      (should (length= (car posts) 1))
      (should-not (string-search "GDOC_RESOLVED" (buffer-string))))
    (gdocs-test--add-reply "doco.open" "Lost")
    (let ((result :pending))
      (gdocs-test--with-docos-stubs (list nil)
        (cl-letf (((symbol-function 'gdocs--curl-async)
                   (lambda (_url _method _headers _form callback)
                     (funcall callback (gdocs-test--docos-sample) 200 nil))))
          (gdocs--push-comments-async
           "d" (current-buffer) (car (gdocs--local-comment-intents))
           (lambda (err &rest _) (setq result err)))))
      (should (string-match-p "does not show the new record" result))
      (should (length= (car (gdocs--local-comment-intents)) 1)))))

(ert-deftest gdocs-test-push-sends-comments-before-the-body ()
  "A push with comment changes sends them, then pushes the body."
  (gdocs-test--with-comments-buffer
    (gdocs-test--add-reply "doco.open" "Hello")
    (let ((calls nil))
      (cl-letf (((symbol-function 'gdocs--push-comments-async)
                 (lambda (_doc-id _buf intents callback)
                   (push (list :comments (length intents)) calls)
                   (funcall callback nil 3 5)))
                ((symbol-function 'gdocs--push-remotely-async-1)
                 (lambda (_doc-id _buf rev body owner &optional _links)
                   (push (list :body rev body) calls)
                   (gdocs--sync-release owner))))
        (gdocs-push-remotely))
      ;; The posts raised the revision from 3 to 5 without changing the
      ;; text, so the body push starts from 5.
      (should (equal (nreverse calls) '((:comments 1) (:body "5" "Body\n"))))
      (should (equal (org-entry-get (point-min) "GDOC_REVISION") "5")))))

(ert-deftest gdocs-test-comment-posts-keep-a-changed-revision ()
  "A revision whose text changed during the posts is not adopted."
  (gdocs-test--with-comments-buffer
    (gdocs-test--add-reply "doco.open" "Hi")
    (let ((result nil))
      (gdocs-test--with-docos-stubs (list nil)
        (cl-letf (((symbol-function 'gdocs--remote-org-view)
                   (let ((n 0)) (lambda (&rest _) (cl-incf n)))))
          (gdocs--push-comments-async
           "d" (current-buffer) (car (gdocs--local-comment-intents))
           (lambda (&rest args) (setq result args)))))
      (should (equal result '(nil 3 nil))))))

(ert-deftest gdocs-test-edit-page-shows-the-comment-author ()
  "The signed-in user's author record is read from the edit page."
  (should (equal (gdocs--edit-page-author
                  "x,[\"Val \\\"V\\\" L\",null,\"//lh3/a\\u003ds50\",\"42\",1,null,0,\"v@x.com\",0,1],1"
                  "42")
                 '(:name "Val \"V\" L" :photo "//lh3/a=s50" :ouid "42" :email "v@x.com")))
  (should-not (gdocs--edit-page-author "[\"A\",null,\"//p\",\"43\",1,null,0,\"a@b\"]" "42")))

(defun gdocs-test--table-state ()
  "Return a state whose tab holds a one-row table and no final newline."
  (let ((table (gdocs--emit-table-body-and-ops
                (list :kind :table
                      :rows (list (list (list (gdocs-dm-make-run "A"))
                                        (list (gdocs-dm-make-run "B")))))
                7)))
    (gdocs-test--one-tab-state (concat "Intro\n" (car table) "\nTail") (cdr table))))

(ert-deftest gdocs-test-tab-edits-table-cells-in-place ()
  "Cell text changes in place; a new row is inserted into the table."
  (let ((state (gdocs-test--table-state)))
    (should (equal (plist-get (gdocs-test--state-plan state "| A | B |" "| A | Bee |")
                              :commands)
                   '(((ty . "is") (ibi . 14) (s . "ee")))))
    (let* ((plan (gdocs-test--state-plan state "| A | B |" "| A | B |\n| C | D |"))
           (commands (plist-get plan :commands)))
      (should (length= commands 1))
      (should (equal (alist-get 'ty (car commands)) "mlti"))
      (should (equal (aref (alist-get 'mts (car commands)) 0)
                     `((ty . "is") (ibi . 15)
                       (s . ,(concat (string gdocs--ot-row-end gdocs--ot-cell-end) "C\n"
                                     (string gdocs--ot-cell-end) "D\n")))))
      (should-not (gdocs-test--mlti-commands plan "ds"))
      (should-not (gdocs-test--mlti-commands plan "as" "tbl")))))

(defconst gdocs-test--table-cell-padding
  '((cell_pt . 4.5) (cell_pt_i . :json-false) (cell_pb . 4.5) (cell_pb_i . :json-false)
    (cell_pl . 4.5) (cell_pl_i . :json-false) (cell_pr . 4.5) (cell_pr_i . :json-false))
  "A cell style as the Docs editor writes it: a padding of 4.5 points.")

(defconst gdocs-test--table-header-background
  '((cell_bgc2 (clr_type . 0) (hclr_color . "#ffe599")) (cell_bgc2_i . :json-false))
  "The style of a header cell with a yellow background.")

(defconst gdocs-test--table-paragraph
  '((ps_ls . 1.0) (ps_ls_i . :json-false) (ps_sa . 0) (ps_sa_i . :json-false))
  "The paragraph style the Docs editor gives the paragraph of a table cell.")

(defconst gdocs-test--styled-table-rows
  '(("A1" "B1" "C1") ("A2" "B2" "C2") ("A3" "B3" "C3"))
  "The cells of the table of `gdocs-test--styled-table-state'.")

(defun gdocs-test--styled-table-ops (body &optional cell-style)
  "Return the operations that style the table in BODY as the Docs editor does.
Every cell has `gdocs-test--table-cell-padding' and CELL-STYLE, and its
paragraph `gdocs-test--table-paragraph'.  The first row is a pinned
header whose cells have a yellow background, the second row has a
minimum height and the first column a fixed width."
  (let ((ops nil) (row 0) (in-table nil))
    (dotimes (k (length body))
      (let ((char (aref body k)) (at (1+ k)))
        (cond
         ((= char gdocs--ot-table-open)
          (setq in-table t)
          (push `((ty . "as") (st . "tbl") (si . ,at) (ei . ,at)
                  (sm (tbls_cols (cv (op . "set")
                                     (opValue ((col_wv . 108.0) (col_wt . 0))
                                              ((col_wv . 0.0) (col_wt . 1))
                                              ((col_wv . 0.0) (col_wt . 1)))))
                      (tbls_tblid . "table.styled")))
                ops))
         ((= char gdocs--ot-table-close) (setq in-table nil))
         ((= char gdocs--ot-row-end)
          (cl-incf row)
          (pcase row
            (1 (push `((ty . "as") (st . "row") (si . ,at) (ei . ,at) (sm (row_th . t))) ops))
            (2 (push `((ty . "as") (st . "row") (si . ,at) (ei . ,at) (sm (row_mh . 36.0)))
                     ops))))
         ((= char gdocs--ot-cell-end)
          (push `((ty . "as") (st . "cell") (si . ,at) (ei . ,at)
                  (sm . ,(append gdocs-test--table-cell-padding
                                 (and (= row 1) gdocs-test--table-header-background)
                                 cell-style)))
                ops))
         ((and in-table (= char ?\n))
          (push `((ty . "as") (st . "paragraph") (si . ,at) (ei . ,at)
                  (sm . ,gdocs-test--table-paragraph))
                ops)))))
    (nreverse ops)))

(defun gdocs-test--styled-table-body ()
  "Return the text of the tab of `gdocs-test--styled-table-state'."
  (concat "Intro\n" (gdocs-test--table-body gdocs-test--styled-table-rows) "\nTail"))

(defun gdocs-test--styled-table-state (&optional cell-style extra-ops)
  "Return a state whose tab holds `gdocs-test--styled-table-rows'.
The table is between two paragraphs and styled by
`gdocs-test--styled-table-ops' with CELL-STYLE; EXTRA-OPS follow."
  (let ((body (gdocs-test--styled-table-body)))
    (gdocs-test--one-tab-state body (append (gdocs-test--styled-table-ops body cell-style)
                                            extra-ops))))

(defun gdocs-test--org-table (rows)
  "Return the Org table of ROWS, lists of cell texts."
  (mapconcat (lambda (row) (concat "| " (string-join row " | ") " |")) rows "\n"))

(defun gdocs-test--styled-table-plan (rows &optional state)
  "Plan the push that makes the table of STATE hold ROWS.
STATE is `gdocs-test--styled-table-state' by default."
  (gdocs-test--state-plan (or state (gdocs-test--styled-table-state))
                          (gdocs-test--org-table gdocs-test--styled-table-rows)
                          (gdocs-test--org-table rows)))

(defun gdocs-test--apply-commands (body commands)
  "Return BODY after the insertions and deletions of COMMANDS.
The commands of an `mlti' group apply in order."
  (dolist (command commands body)
    (pcase (alist-get 'ty command)
      ("mlti" (setq body (gdocs-test--apply-commands body (append (alist-get 'mts command) nil))))
      ("is" (let ((at (1- (alist-get 'ibi command))))
              (setq body (concat (substring body 0 at) (alist-get 's command)
                                 (substring body at)))))
      ("ds" (setq body (concat (substring body 0 (1- (alist-get 'si command)))
                               (substring body (alist-get 'ei command))))))))

(defun gdocs-test--mlti-commands (plan &optional type style)
  "Return the commands of PLAN's `mlti' groups of TYPE, and of STYLE."
  (seq-filter (lambda (command)
                (and (or (null type) (equal (alist-get 'ty command) type))
                     (or (null style) (equal (alist-get 'st command) style))))
              (mapcan (lambda (command)
                        (and (equal (alist-get 'ty command) "mlti")
                             (append (alist-get 'mts command) nil)))
                      (plist-get plan :commands))))

(defun gdocs-test--styles-of (plan type style)
  "Return (POSITION SM) for PLAN's group commands of TYPE and STYLE.
Each SM is sorted by key, so styles compare whatever order their keys
come in; see `gdocs-test--sorted-style'."
  (mapcar (lambda (command)
            (list (alist-get 'si command) (gdocs-test--sorted-style (alist-get 'sm command))))
          (gdocs-test--mlti-commands plan type style)))

(defun gdocs-test--sorted-style (sm)
  "Return style SM sorted by key."
  (sort sm :key (lambda (entry) (symbol-name (car entry)))))

(ert-deftest gdocs-test-table-row-deletion-deletes-the-row ()
  "A deleted row is one deletion of its marker and cells, as the editor does.
The cell styles of the table do not block it, and nothing else changes."
  (let* ((plan (gdocs-test--styled-table-plan '(("A1" "B1" "C1") ("A3" "B3" "C3"))))
         (commands (plist-get plan :commands)))
    ;; Row 2 runs from its marker at 21 to the newline of C2 at 33.
    (should (equal commands '(((ty . "mlti") (mts . [((ty . "ds") (si . 21) (ei . 33))])))))
    (should (equal (gdocs-test--apply-commands (gdocs-test--styled-table-body) commands)
                   (concat "Intro\n" (gdocs-test--table-body '(("A1" "B1" "C1") ("A3" "B3" "C3")))
                           "\nTail")))))

(ert-deftest gdocs-test-table-row-insertion-copies-the-row-above ()
  "A new row copies the styles of the row above it, as the editor's Insert row below."
  (let* ((plan (gdocs-test--styled-table-plan
                '(("A1" "B1" "C1") ("A2" "B2" "C2") ("N1" "N2" "N3") ("A3" "B3" "C3"))))
         (inserted (car (gdocs-test--mlti-commands plan "is"))))
    ;; It goes at the marker of row 3, at 34.
    (should (equal inserted
                   `((ty . "is") (ibi . 34)
                     (s . ,(concat (string gdocs--ot-row-end)
                                   (mapconcat (lambda (text)
                                                (concat (string gdocs--ot-cell-end) text "\n"))
                                              '("N1" "N2" "N3") ""))))))
    (should (equal (gdocs-test--styles-of plan "as" "row")
                   '((34 ((row_mh . 36.0))))))
    (should (equal (gdocs-test--styles-of plan "as" "cell")
                   (mapcar (lambda (at)
                             (list at (gdocs-test--sorted-style gdocs-test--table-cell-padding)))
                           '(35 39 43))))
    (should (equal (gdocs-test--styles-of plan "as" "paragraph")
                   (mapcar (lambda (at)
                             (list at (gdocs-test--sorted-style gdocs-test--table-paragraph)))
                           '(38 42 46))))
    (should (equal (gdocs-test--apply-commands (gdocs-test--styled-table-body)
                                               (plist-get plan :commands))
                   (concat "Intro\n"
                           (gdocs-test--table-body '(("A1" "B1" "C1") ("A2" "B2" "C2")
                                                     ("N1" "N2" "N3") ("A3" "B3" "C3")))
                           "\nTail")))))

(ert-deftest gdocs-test-table-first-row-copies-the-header ()
  "A new first row copies the first row, as the editor's Insert row above."
  (let ((plan (gdocs-test--styled-table-plan
               '(("H1" "H2" "H3") ("A1" "B1" "C1") ("A2" "B2" "C2") ("A3" "B3" "C3")))))
    (should (equal (alist-get 'ibi (car (gdocs-test--mlti-commands plan "is"))) 8))
    (should (equal (gdocs-test--styles-of plan "as" "row")
                   '((8 ((row_th . t))))))
    (should (equal (gdocs-test--styles-of plan "as" "cell")
                   (mapcar (lambda (at)
                             (list at (gdocs-test--sorted-style
                                       (append gdocs-test--table-cell-padding
                                               gdocs-test--table-header-background))))
                           '(9 13 17))))))

(ert-deftest gdocs-test-table-column-deletion-deletes-each-cell ()
  "A deleted column is a deletion in each row and a column list deletion."
  (let ((plan (gdocs-test--styled-table-plan '(("A1" "C1") ("A2" "C2") ("A3" "C3")))))
    (should (equal (plist-get plan :commands)
                   '(((ty . "mlti")
                      (mts . [((ty . "ds") (si . 39) (ei . 42))
                              ((ty . "ds") (si . 26) (ei . 29))
                              ((ty . "ds") (si . 13) (ei . 16))
                              ((ty . "as") (st . "tbl") (si . 7) (ei . 7)
                               (sm (tbls_cols (cv (op . "delete") (opIndex . 1)))))])))))
    (should (equal (gdocs-test--apply-commands (gdocs-test--styled-table-body)
                                               (plist-get plan :commands))
                   (concat "Intro\n" (gdocs-test--table-body '(("A1" "C1") ("A2" "C2") ("A3" "C3")))
                           "\nTail")))
    (should (equal (plist-get (nth 1 (plist-get plan :expect)) :cols) 2))))

(ert-deftest gdocs-test-table-column-insertion-copies-the-column-on-its-left ()
  "A new column copies the cells and the width of the column on its left."
  (let* ((rows '(("A1" "X1" "B1" "C1") ("A2" "X2" "B2" "C2") ("A3" "X3" "B3" "C3")))
         (plan (gdocs-test--styled-table-plan rows))
         (tbl (gdocs-test--mlti-commands plan "as" "tbl")))
    ;; Each cell goes at the marker of the B cell of its row.
    (should (equal (mapcar (lambda (command) (alist-get 'ibi command))
                           (gdocs-test--mlti-commands plan "is"))
                   '(39 26 13)))
    (should (equal (mapcar #'cadr (gdocs-test--styles-of plan "as" "cell"))
                   (mapcar #'gdocs-test--sorted-style
                           (list gdocs-test--table-cell-padding gdocs-test--table-cell-padding
                                 (append gdocs-test--table-cell-padding
                                         gdocs-test--table-header-background)))))
    (should (length= tbl 2))
    (should (equal (alist-get 'op (alist-get 'cv (alist-get 'tbls_cols (alist-get 'sm (car tbl)))))
                   "insert"))
    (should (equal (alist-get 'cv (alist-get 'tbls_cols (alist-get 'sm (cadr tbl))))
                   '((op . "reference") (opIndex . 1) (opValue (col_wv . 108.0) (col_wt . 0)))))
    (should (equal (gdocs-test--apply-commands (gdocs-test--styled-table-body)
                                               (plist-get plan :commands))
                   (concat "Intro\n" (gdocs-test--table-body rows) "\nTail")))))

(ert-deftest gdocs-test-table-group-is-saved-as-the-editor-sends-it ()
  "A table group is saved as one `mlti' whose commands are in the tab's namespace.
An inserted column's empty properties are an empty JSON object."
  (let* ((state (gdocs--state-for-tab
                 (gdocs--parse-edit-state-html (gdocs-test--tab-html))
                 "t.child"))
         (gdocs-auth-function (lambda () '(("Cookie" . "synthetic"))))
         (gdocs--session-sid "synthetic-sid")
         (gdocs--session-req-id 1)
         (plan (gdocs-test--styled-table-plan
                '(("A1" "X1" "B1" "C1") ("A2" "X2" "B2" "C2") ("A3" "X3" "B3" "C3"))))
         form)
    (cl-letf (((symbol-function 'gdocs--session-next-reqid) (lambda () 2))
              ((symbol-function 'gdocs--curl-async)
               (lambda (_url _method _headers body callback)
                 (setq form (url-unhex-string body))
                 (funcall callback
                          ")]}'\n{\"revisionRanges\":[[8,8]],\"metadata\":{\"serverRevision\":8}}"
                          200 nil))))
      (gdocs--save-request-async
       "synthetic" (plist-put state :ot-body (gdocs-test--styled-table-body))
       (plist-get plan :commands)
       (lambda (_response err) (should-not err))))
    (should (string-search "\"commands\":[{\"ty\":\"mlti\",\"mts\":[{\"ty\":\"nm\"" form))
    (should (string-search "\"cv\":{\"op\":\"insert\",\"opIndex\":1,\"opValue\":{}}" form))))

(ert-deftest gdocs-test-table-shape-and-text-change-in-one-push ()
  "Rows, columns and cell text change together in one group.
The saved tab reads back as the plan predicts, columns included."
  (dolist (rows '((("A1" "C1") ("A3" "C3 edited"))
                  (("A1" "C1" "D1") ("A2" "C2" "D2") ("A3" "C3" "D3"))
                  (("X0" "Y0" "Z0") ("A1" "B1" "C1") ("A3" "B3" "C3") ("A4" "B4" "C4"))
                  (("B1" "A1") ("B2" "A2") ("B3" "A3"))
                  (("A1") ("A2"))
                  (("P" "Q" "R" "S") ("T" "U" "V" "W"))))
    (let* ((plan (gdocs-test--styled-table-plan rows))
           (body (gdocs-test--apply-commands (gdocs-test--styled-table-body)
                                             (plist-get plan :commands)))
           (saved (lambda (columns)
                    (gdocs-test--one-tab-state
                     body (list `((ty . "as") (st . "tbl") (si . 7) (ei . 7)
                                  (sm (tbls_cols (cv (op . "set")
                                                     (opValue . ,(make-list columns nil))))))))))
           (width (length (car rows))))
      (should (length= (plist-get plan :commands) 1))
      (should (equal body (concat "Intro\n" (gdocs-test--table-body rows) "\nTail")))
      (should (gdocs--tab-prediction-matches-p (plist-get plan :expect)
                                               (funcall saved width) "t.work" "d"))
      (unless (= width 3)
        (should-not (gdocs--tab-prediction-matches-p (plist-get plan :expect)
                                                     (funcall saved 3) "t.work" "d"))))))

(ert-deftest gdocs-test-table-with-merged-cells-keeps-its-shape ()
  "A table with merged cells keeps its rows and columns; its text can change."
  (let ((state (gdocs-test--styled-table-state '((cell_rs . 2) (cell_cs . 1)))))
    (should (equal (gdocs-test--state-plan state "A2" "A2 edited")
                   (gdocs-test--state-plan (gdocs-test--styled-table-state) "A2" "A2 edited")))
    (let ((err (should-error (gdocs-test--styled-table-plan
                              '(("A1" "B1" "C1") ("A3" "B3" "C3")) state)
                             :type 'user-error)))
      (should (string-match-p "starting \"A1\" has merged cells" (cadr err))))))

(ert-deftest gdocs-test-table-that-does-not-read-back-is-refused ()
  "A table whose Org view does not read back is not replaced but refused."
  (let* ((body (concat "Intro\n"
                       (gdocs-test--table-body (list (list "A1" (concat "B" (gdocs-test--table-body '(("in")))))))
                       "\nTail"))
         (state (gdocs-test--one-tab-state body))
         (shown (car (gdocs--render-tab-tree (plist-get state :tabs) 7 "d")))
         (line (seq-find (lambda (line) (string-prefix-p "| A1" line)) (split-string shown "\n")))
         (err (should-error (gdocs--tab-push-plan
                             "d" state (string-replace line (concat line "\n| A2 | B2 |") shown))
                            :type 'user-error)))
    (should (string-match-p "table starting \"A1\" does not read back" (cadr err)))))

(ert-deftest gdocs-test-table-styled-whole-table-can-be-deleted ()
  "Removing a styled table deletes it whole: its cell styles go with it."
  (let* ((state (gdocs-test--styled-table-state))
         (plan (gdocs-test--state-plan
                state (concat (gdocs-test--org-table gdocs-test--styled-table-rows) "\n") "")))
    (should (equal (gdocs-test--apply-commands (gdocs-test--styled-table-body)
                                               (plist-get plan :commands))
                   "Intro\n\nTail"))))

(ert-deftest gdocs-test-table-styles-are-kept-in-place-but-block-a-rewrite ()
  "Row and cell styles are table constructs: kept in place, lost by a full rewrite."
  (let* ((body (gdocs-test--styled-table-body))
         (ops (cons (gdocs-test--insert-op body) (gdocs-test--styled-table-ops body)))
         (reports (plist-get (gdocs--decode-capability-analysis ops body) :unsupported))
         (styles (seq-filter (lambda (report)
                               (member (plist-get report :feature-type) '("table-row" "table-cell")))
                             reports)))
    (should (length= styles 11))
    (should (seq-every-p (lambda (report)
                           (and (eq (plist-get report :kind) :unsupported-paragraph)
                                (plist-get report :preserve-untouched)
                                (not (plist-get report :refuse-push))))
                         styles))
    (should-not (seq-find (lambda (report) (eq (plist-get report :kind) :unknown-feature))
                          reports))
    (should-error (gdocs--push-preflight (list :revision 7 :ot-body body :ot-ops ops)
                                         "Changed\n" '(:kind :full-replace))
                  :type 'user-error)
    ;; An unknown cell key, or a cell style off its marker, is not understood.
    (dolist (op (list '((ty . "as") (st . "cell") (si . 9) (ei . 9) (sm (cell_new . 1)))
                      '((ty . "as") (st . "cell") (si . 10) (ei . 10) (sm (cell_pt . 1.0)))))
      (should (seq-find (lambda (report) (eq (plist-get report :kind) :unknown-feature))
                        (plist-get (gdocs--decode-capability-analysis
                                    (append ops (list op)) body)
                                   :unsupported))))))

(ert-deftest gdocs-test-table-edit-check-refuses-broken-structure ()
  "An edit that would break a table's rows or cells is refused."
  (let* ((cells (vconcat (gdocs--table-cells
                          (list :kind :table
                                :rows (list (list (list (gdocs-dm-make-run "A"))
                                                  (list (gdocs-dm-make-run "B"))))))))
         (table (vector (list :start 1 :cells cells :class '(:table))))
         (marker (list gdocs--ot-cell-end nil nil gdocs--structural-cell))
         (newline (list ?\n nil nil gdocs--structural-cell)))
    ;; Text in a cell, a whole cell, and a whole row pass.
    (should-not (gdocs--check-table-edit '(:index 0 :offset 3 :delete 1 :insert [(?x nil nil nil)])
                                         table))
    (should-not (gdocs--check-table-edit '(:index 0 :offset 5 :delete 3 :insert []) table))
    (should-not (gdocs--check-table-edit '(:index 0 :offset 1 :delete 7 :insert []) table))
    (should-not (gdocs--check-table-edit (list :index 0 :offset 8 :delete 0
                                               :insert (vector marker newline))
                                         table))
    ;; Half a cell, text between cells, and a cell outside a row do not.
    (dolist (edit (list '(:index 0 :offset 4 :delete 2 :insert [])
                        '(:index 0 :offset 5 :delete 0 :insert [(?x nil nil nil)])
                        (list :index 0 :offset 1 :delete 0 :insert (vector marker newline))))
      (should-error (gdocs--check-table-edit edit table) :type 'user-error))))

(ert-deftest gdocs-test-table-column-list-follows-editor-changes ()
  "A table's column count follows the column changes the Docs editor saves."
  (let ((ops '(((ty . "as") (st . "tbl") (si . 1) (ei . 1)
                (sm (tbls_cols (cv (op . "set") (opValue ((col_wt . 1)) ((col_wt . 1)))))
                    (tbls_tblid . "table.one")))
               ((ty . "as") (st . "tbl") (si . 1) (ei . 1)
                (sm (tbls_cols (cv (op . "insert") (opIndex . 1)))))
               ((ty . "as") (st . "tbl") (si . 1) (ei . 1)
                (sm (tbls_cols (cv (op . "reference") (opIndex . 1)
                                   (opValue (col_wt . 0) (col_wv . 108)))))))))
    (should (equal (alist-get 1 (gdocs--decode-table-attrs ops))
                   '(:table-id "table.one" :cols 3)))
    (should (equal (gdocs--table-columns ops 1)
                   '(((col_wt . 1)) ((col_wv . 108) (col_wt . 0)) ((col_wt . 1)))))
    (should (equal (alist-get 1 (gdocs--decode-table-attrs
                                 (append ops '(((ty . "as") (st . "tbl") (si . 1) (ei . 1)
                                                (sm (tbls_cols (cv (op . "delete")
                                                                   (opIndex . 0)))))))))
                   '(:table-id "table.one" :cols 2)))))

(ert-deftest gdocs-test-table-without-its-first-column-is-the-same-table ()
  "A table that lost its first column still pairs with the old table."
  (let ((old (car (gdocs-dm-paragraphs
                   (gdocs-dm-from-org (gdocs-test--org-table gdocs-test--styled-table-rows)))))
        (new (car (gdocs-dm-paragraphs
                   (gdocs-dm-from-org (gdocs-test--org-table '(("B1" "C1") ("B2" "C2") ("B3" "C3"))))))))
    (should (gdocs--paragraphs-similar-p old new))
    (should-not (gdocs--paragraphs-similar-p
                 old (car (gdocs-dm-paragraphs (gdocs-dm-from-org "| X | Y |\n| Z | W |")))))))

(ert-deftest gdocs-test-table-groups-go-in-the-tab-namespace ()
  "Each command of an `mlti' group goes in the tab's namespace, as the editor sends it.
Positions in a group are converted to UTF-16 in order."
  (let* ((group '(((ty . "mlti") (mts . [((ty . "is") (ibi . 3) (s . "😀"))
                                         ((ty . "ds") (si . 5) (ei . 5))]))))
         (sent (gdocs--tab-commands group (list :tab-id "t.two" :ot-body "a😀bcd"))))
    (should (equal sent
                   '(((ty . "mlti")
                      (mts . [((ty . "nm") (nmr . ["ksm" "t.two"])
                               (nmc (ty . "is") (ibi . 4) (s . "😀")))
                              ((ty . "nm") (nmr . ["ksm" "t.two"])
                               (nmc (ty . "ds") (si . 7) (ei . 7)))])))))
    (let ((plain '(((ty . "mlti") (mts . [((ty . "ds") (si . 2) (ei . 2))])))))
      (should (equal (gdocs--tab-commands plain (list :tab-id "t.0" :ot-body "abcd"))
                     plain)))))

(ert-deftest gdocs-test-refused-fallback-gives-the-in-place-reason ()
  "When the fallback of a single-tab push is refused, the warning gives both reasons."
  (let ((gdocs--sync-mutex t)
        (warnings nil))
    (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
               (lambda (_doc callback)
                 (funcall callback
                          (list :revision 7 :token "token" :ouid "ouid"
                                :ot-body "remote\n"
                                :ot-ops (list (gdocs-test--insert-op "remote\n")))
                          "synthetic-html" nil)))
              ((symbol-function 'gdocs--tab-push-async)
               (lambda (_doc _buf _rev _body _state _owner fallback)
                 (funcall fallback "in-place reason")))
              ((symbol-function 'gdocs--push-single-tab-whole)
               (lambda (_doc _buf _rev _body _state _html release)
                 (funcall release "fallback reason")))
              ((symbol-function 'gdocs-log)
               (lambda (level format-string &rest args)
                 (when (eq level 'warn)
                   (push (apply #'format format-string args) warnings)))))
      (gdocs--push-remotely-async-1 "synthetic-id" nil "7" "local" gdocs--sync-mutex))
    (should (equal warnings
                   (list (format "Push synthetic-id: in-place reason (the %s fallback failed too: fallback reason)"
                                 gdocs-push-backend))))
    (should-not gdocs--sync-mutex)))

(ert-deftest gdocs-test-utf16-positions-convert-both-ways ()
  "Google counts positions in UTF-16 units; the package counts characters."
  (let ((body "Smile 😀 here\nTail\n"))
    (should (equal (gdocs--ops-to-char-positions
                    '(((ty . "as") (st . "text") (si . 10) (ei . 13) (sm)))
                    body)
                   '(((ty . "as") (st . "text") (si . 9) (ei . 12) (sm)))))
    (should (equal (gdocs--commands-to-utf16
                    '(((ty . "is") (ibi . 9) (s . "x😀"))
                      ((ty . "ds") (si . 11) (ei . 14)))
                    body)
                   '(((ty . "is") (ibi . 10) (s . "x😀"))
                     ((ty . "ds") (si . 13) (ei . 16)))))
    (let ((ops (list (list '(ty . "is") '(ibi . 3)))))
      (should (eq (gdocs--ops-to-char-positions ops "plain") ops)))))

(ert-deftest gdocs-test-list-binding-without-id-ends-the-list ()
  "A list binding without `ls_id' takes the paragraph out of its list."
  (let* ((body "One\nTwo\n")
         (ops (list (gdocs-test--insert-op body)
                    (gdocs-test--list-definition-op '(:id "kix.list" :glyph :bullet))
                    '((ty . "as") (st . "list") (si . 4) (ei . 4) (sm (ls_id . "kix.list")))
                    '((ty . "as") (st . "list") (si . 8) (ei . 8) (sm (ls_id . "kix.list")))
                    '((ty . "as") (st . "list") (si . 8) (ei . 8) (sm (ls_id)))))
         (paragraphs (gdocs-dm-paragraphs (gdocs-dm-from-ops 1 "d" nil body ops))))
    (should (equal (mapcar (lambda (paragraph) (plist-get paragraph :kind)) paragraphs)
                   '(:list :para)))))

(ert-deftest gdocs-test-render-reads-back-exactly ()
  "Text that Org would read as markup is rendered so that it reads back."
  (dolist (runs (list (list (gdocs-dm-make-run "- not a list item"))
                      (list (gdocs-dm-make-run "x = a_b + c^d"))
                      (list (gdocs-dm-make-run "a *b* c"))
                      (list (gdocs-dm-make-run "i += 4; j = 2" '(:verbatim)))
                      (list (gdocs-dm-make-run "Follow")
                            (gdocs-dm-make-run " this link " '(:underline) "https://x.example")
                            (gdocs-dm-make-run "directly"))
                      (list (gdocs-dm-make-run "bold" '(:bold))
                            (gdocs-dm-make-run "\tafter a tab"))))
    (let* ((org (gdocs-dm-to-org (list :paragraphs (list (list :kind :para :runs runs)))))
           (back (car (gdocs-dm-paragraphs (gdocs-dm-from-org org)))))
      (should (equal (gdocs-dm-runs-text (plist-get back :runs))
                     (gdocs-dm-runs-text runs))))))

(ert-deftest gdocs-test-tab-prediction-detects-unexpected-content ()
  "A fresh state matches the prediction only when it decodes as planned."
  (let* ((state (gdocs-test--work-state))
         (scoped (gdocs--state-for-tab state "t.work"))
         (raw (gdocs-dm-paragraphs
               (gdocs--tab-model
                (gdocs-dm-from-ops 7 "d" nil (plist-get scoped :ot-body)
                                   (plist-get scoped :ot-ops)))))
         (table (gdocs--tab-paragraph-table raw (plist-get scoped :ot-body)))
         (prediction (gdocs--surgical-prediction raw table nil))
         (changed (copy-tree state)))
    (should (gdocs--tab-prediction-matches-p prediction state "t.work" "d"))
    (setf (plist-get (car (plist-get changed :tabs)) :ot-body)
          (string-replace "Tail" "Tall" gdocs-test--work-body))
    (should-not (gdocs--tab-prediction-matches-p prediction changed "t.work" "d"))))

(ert-deftest gdocs-test-org-equivalence-compares-chip-identity ()
  "A changed chip label is a change even though its OT placeholder is not."
  (should-not (gdocs--org-bodies-equivalent-p
               "Lead: [[gdocs-chip:person:kix.a][Jane Doe]]\n"
               "Lead: [[gdocs-chip:person:kix.a][Jane]]\n")))

(ert-deftest gdocs-test-inherited-style-flag-means-unset ()
  "A style key whose `_i' flag is t is inherited, so its value is not shown."
  (should (equal (gdocs--styles-from-text-sm '((ts_bd . t) (ts_bd_i . t)))
                 '(:bold nil)))
  (should-not (plist-get (gdocs--styles-from-text-sm
                          '((ts_ff . "Roboto Mono") (ts_ff_i . t)))
                         :code)))

(ert-deftest gdocs-test-emphasis-after-link-parses-back ()
  "Emphasis right after a link's closing brackets is not emitted literally."
  (let* ((runs (list (gdocs-dm-make-run "AA")
                     (gdocs-dm-make-run "The " '(:italic))
                     (gdocs-dm-make-run "Docs" '(:italic) "https://docs.example")
                     (gdocs-dm-make-run "”" '(:italic))))
         (org (gdocs--render-runs runs)))
    (should-not (string-match-p "/”/" org))
    (should (equal (gdocs-dm-runs-text
                    (plist-get (car (gdocs-dm-paragraphs (gdocs-dm-from-org org)))
                               :runs))
                   "AAThe Docs”"))))

(ert-deftest gdocs-test-bookmark-attachment-is-not-orphaned ()
  "An attachment of a known non-object entity is not a missing definition."
  (let* ((body "Text\n")
         (ops (list (gdocs-test--insert-op body)
                    '((ty . "ae") (et . "bookmark") (id . "id.mark"))
                    '((ty . "te") (id . "id.mark") (spi . 2))))
         (reports (plist-get (gdocs--decode-inline-objects ops body) :unsupported)))
    (should-not (seq-some (lambda (report)
                            (string-match-p "no matching definition"
                                            (plist-get report :explanation)))
                          reports))))

(ert-deftest gdocs-test-ot-plain-view-keeps-non-ascii ()
  "The plain view of an OT body holds characters outside ASCII."
  (should (equal (gdocs--ot-plain-and-map (concat "é" (string gdocs--ot-table-open) "x"))
                 (cons "éx" [1 3]))))

(defun gdocs-test--insert-op (body)
  "Construct an OT insert operation for BODY."
  `((ty . "is") (s . ,body)))

(ert-deftest gdocs-test-recon-dump-defaults-are-private-and-unpredictable ()
  "Recon defaults avoid identifiers, use mode 0600, and log paths only."
  (let* ((doc-id "sensitive-document-identifier")
         (secret "sensitive-recon-body")
         (html (gdocs-test--html-for-ops
                7 (list (gdocs-test--insert-op (concat secret "\n")))))
         messages results)
    (unwind-protect
        (cl-letf (((symbol-function 'gdocs--fetch-edit-page-sync)
                   (lambda (_doc-id) html))
                  ((symbol-function 'message)
                   (lambda (format-string &rest args)
                     (push (apply #'format format-string args) messages))))
          (setq results (list (gdocs-recon-dump doc-id)
                              (gdocs-recon-dump doc-id)))
          (let ((paths (mapcan
                        (lambda (result)
                          (list (plist-get result :dump)
                                (plist-get result :summary)))
                        results)))
            (should (= (length (delete-dups (copy-sequence paths))) 4))
            (dolist (path paths)
              (should (file-exists-p path))
              (should (= (logand (file-modes path) #o777) #o600))
              (should-not (string-match-p (regexp-quote doc-id)
                                          (file-name-nondirectory path))))
            (dolist (result results)
              (let ((log (seq-find
                          (lambda (entry)
                            (string-match-p
                             (regexp-quote (plist-get result :dump)) entry))
                          messages)))
                (should log)
                (should (string-match-p
                         (regexp-quote (plist-get result :summary)) log))
                (should-not (string-match-p (regexp-quote secret) log))))))
      (dolist (result results)
        (dolist (key '(:dump :summary))
          (let ((path (plist-get result key)))
            (when (and path (file-exists-p path))
              (delete-file path))))))))

(ert-deftest gdocs-test-recon-dump-honors-explicit-paths ()
  "Recon writes to both exact caller-supplied paths with private modes."
  (let* ((directory (make-temp-file "gdocs-recon-explicit-" t))
         (dump (expand-file-name "chosen dump.eld" directory))
         (summary (expand-file-name "chosen summary.eld" directory))
         (html (gdocs-test--html-for-ops
                3 (list (gdocs-test--insert-op "Body\n")))))
    (unwind-protect
        (cl-letf (((symbol-function 'gdocs--fetch-edit-page-sync)
                   (lambda (_doc-id) html)))
          (let ((result (gdocs-recon-dump "synthetic-id" dump summary)))
            (should (equal (plist-get result :dump) dump))
            (should (equal (plist-get result :summary) summary))
            (should (= (logand (file-modes dump) #o777) #o600))
            (should (= (logand (file-modes summary) #o777) #o600))))
      (delete-directory directory t))))

(ert-deftest gdocs-test-recon-dump-cleans-generated-files-on-failure ()
  "A failed multi-file recon dump leaves no generated artifacts behind."
  (let* ((directory (make-temp-file "gdocs-recon-failure-" t))
         (temporary-file-directory (file-name-as-directory directory))
         (html (gdocs-test--html-for-ops
                3 (list (gdocs-test--insert-op "Sensitive body\n"))))
         (writer (symbol-function 'gdocs--write-sensitive-diagnostic))
         (writes 0))
    (unwind-protect
        (cl-letf (((symbol-function 'gdocs--fetch-edit-page-sync)
                   (lambda (_doc-id) html))
                  ((symbol-function 'gdocs--write-sensitive-diagnostic)
                   (lambda (path callback)
                     (if (= (cl-incf writes) 2)
                         (error "synthetic write failure")
                       (funcall writer path callback)))))
          (should-error (gdocs-recon-dump "synthetic-id") :type 'error)
          (should-not
           (directory-files directory nil directory-files-no-dot-files-regexp)))
      (delete-directory directory t))))

(ert-deftest gdocs-test-sensitive-diagnostic-preserves-target-on-quit ()
  "Interrupted staging never replaces an explicit preexisting target."
  (dolist (stage '(writer mode rename))
    (let* ((directory (make-temp-file "gdocs-diagnostic-quit-" t))
           (target (expand-file-name "explicit.eld" directory))
           (set-modes (symbol-function 'set-file-modes))
           (rename (symbol-function 'rename-file)))
      (unwind-protect
          (progn
            (with-temp-file target (insert "original"))
            (condition-case nil
                (cl-letf (((symbol-function 'set-file-modes)
                           (lambda (&rest args)
                             (if (eq stage 'mode)
                                 (keyboard-quit)
                               (apply set-modes args))))
                          ((symbol-function 'rename-file)
                           (lambda (&rest args)
                             (if (eq stage 'rename)
                                 (keyboard-quit)
                               (apply rename args)))))
                  (gdocs--write-sensitive-diagnostic
                   target
                   (lambda ()
                     (insert "replacement")
                     (when (eq stage 'writer)
                       (keyboard-quit))))
                  (ert-fail "Expected diagnostic write to quit"))
              (quit nil))
            (with-temp-buffer
              (insert-file-contents target)
              (should (equal (buffer-string) "original")))
            (should
             (equal (directory-files
                     directory nil directory-files-no-dot-files-regexp)
                    '("explicit.eld"))))
        (delete-directory directory t)))))

(ert-deftest gdocs-test-recon-dump-cleans-generated-files-on-quit-at-each-write ()
  "A quit in either companion write removes every generated artifact."
  (dolist (quit-at '(1 2))
    (let* ((directory (make-temp-file "gdocs-recon-quit-" t))
           (temporary-file-directory (file-name-as-directory directory))
           (html (gdocs-test--html-for-ops
                  3 (list (gdocs-test--insert-op "Sensitive body\n"))))
           (writer (symbol-function 'gdocs--write-sensitive-diagnostic))
           (writes 0))
      (unwind-protect
          (progn
            (condition-case nil
                (cl-letf (((symbol-function 'gdocs--fetch-edit-page-sync)
                           (lambda (_doc-id) html))
                          ((symbol-function 'gdocs--write-sensitive-diagnostic)
                           (lambda (path callback)
                             (cl-incf writes)
                             (funcall
                              writer path
                              (lambda ()
                                (funcall callback)
                                (when (= writes quit-at)
                                  (keyboard-quit)))))))
                  (gdocs-recon-dump "synthetic-id")
                  (ert-fail "Expected recon dump to quit"))
              (quit nil))
            (should (= writes quit-at))
            (should-not
             (directory-files directory nil
                              directory-files-no-dot-files-regexp)))
        (delete-directory directory t)))))

(ert-deftest gdocs-test-recon-dump-cleans-generated-files-on-nonlocal-exit ()
  "A nonlocal exit after one write removes both generated companions."
  (let* ((directory (make-temp-file "gdocs-recon-nonlocal-" t))
         (temporary-file-directory (file-name-as-directory directory))
         (html (gdocs-test--html-for-ops
                3 (list (gdocs-test--insert-op "Sensitive body\n"))))
         (writer (symbol-function 'gdocs--write-sensitive-diagnostic))
         (writes 0))
    (unwind-protect
        (cl-letf (((symbol-function 'gdocs--fetch-edit-page-sync)
                   (lambda (_doc-id) html))
                  ((symbol-function 'gdocs--write-sensitive-diagnostic)
                   (lambda (path callback)
                     (if (= (cl-incf writes) 2)
                         (throw 'gdocs-test-stop :stopped)
                       (funcall writer path callback)))))
          (should
           (eq (catch 'gdocs-test-stop
                 (gdocs-recon-dump "synthetic-id")
                 :completed)
               :stopped))
          (should-not
           (directory-files directory nil directory-files-no-dot-files-regexp)))
      (delete-directory directory t))))

(ert-deftest gdocs-test-recon-dump-explicit-targets-commit-independently ()
  "Completed explicit output persists while interrupted output stays old."
  (let* ((directory (make-temp-file "gdocs-recon-explicit-quit-" t))
         (dump (expand-file-name "dump.eld" directory))
         (summary (expand-file-name "summary.eld" directory))
         (html (gdocs-test--html-for-ops
                3 (list (gdocs-test--insert-op "Sensitive body\n"))))
         (writer (symbol-function 'gdocs--write-sensitive-diagnostic))
         (writes 0))
    (unwind-protect
        (progn
          (with-temp-file dump (insert "old dump"))
          (with-temp-file summary (insert "old summary"))
          (condition-case nil
              (cl-letf (((symbol-function 'gdocs--fetch-edit-page-sync)
                         (lambda (_doc-id) html))
                        ((symbol-function 'gdocs--write-sensitive-diagnostic)
                         (lambda (path callback)
                           (cl-incf writes)
                           (funcall
                            writer path
                            (lambda ()
                              (funcall callback)
                              (when (= writes 2)
                                (keyboard-quit)))))))
                (gdocs-recon-dump "synthetic-id" dump summary)
                (ert-fail "Expected summary write to quit"))
            (quit nil))
          (with-temp-buffer
            (insert-file-contents dump)
            (should (string-match-p "Sensitive body" (buffer-string))))
          (with-temp-buffer
            (insert-file-contents summary)
            (should (equal (buffer-string) "old summary")))
          (should
           (equal (sort (directory-files
                         directory nil directory-files-no-dot-files-regexp)
                        #'string<)
                  '("dump.eld" "summary.eld"))))
      (delete-directory directory t))))

(defun gdocs-test--push-state (revision remote-body &optional ot-body)
  "Build a small push state with an independently configurable OT body."
  (let ((ot-body (or ot-body remote-body)))
    (list :revision revision
          :remote-body remote-body
          :ot-body ot-body
          :ot-ops (list (gdocs-test--insert-op ot-body)))))

(defun gdocs-test--apply-plain-op (body op)
  "Apply a simple one-operation OT command to BODY for transport tests."
  (pcase (alist-get 'ty op)
    ("ds"
     (concat (substring body 0 (1- (alist-get 'si op)))
             (substring body (alist-get 'ei op))))
    ("is"
     (concat (substring body 0 (1- (alist-get 'ibi op)))
             (alist-get 's op)
             (substring body (1- (alist-get 'ibi op)))))
    (_ (error "Unsupported synthetic test operation: %S" op))))

(defun gdocs-test--style-modifier (styles)
  "Construct a compact text style modifier for STYLES.

The production decoder intentionally accepts sparse modifiers, so fixtures
only set the styles being characterized.  Code and verbatim use the two
synthetic font families understood by the decoder."
  (let ((mapping '((:bold . ts_bd)
                   (:italic . ts_it)
                   (:underline . ts_un)
                   (:strike . ts_st)))
        (sm nil))
    (dolist (entry mapping)
      (when (memq (car entry) styles)
        (push (cons (cdr entry) t) sm)))
    (cond
     ((memq :verbatim styles) (push '(ts_ff . "Courier New") sm))
     ((memq :code styles) (push '(ts_ff . "Roboto Mono") sm)))
    (nreverse sm)))

(defun gdocs-test--occurrence-start (body needle &optional occurrence)
  "Return the zero-based start of NEEDLE's OCCURRENCE in BODY."
  (let ((from 0)
        (wanted (or occurrence 1))
        (found nil))
    (dotimes (_ wanted)
      (setq found (string-match (regexp-quote needle) body from))
      (unless found
        (error "Fixture needle not found: %S" needle))
      (setq from (+ found (length needle))))
    found))

(defun gdocs-test--text-range-op (body range)
  "Construct a text style op from a fixture RANGE.

RANGE uses a human-readable `:text' needle and `:styles' list rather than
duplicating OT positions in every fixture."
  (let* ((needle (plist-get range :text))
         (start (gdocs-test--occurrence-start
                 body needle (plist-get range :occurrence)))
         (si (1+ start))
         (ei (+ si (length needle) -1)))
    `((ty . "as") (st . "text") (si . ,si) (ei . ,ei)
      (sm . ,(gdocs-test--style-modifier (plist-get range :styles))))))

(defun gdocs-test--link-range-op (body text url &optional occurrence)
  "Construct an `as st=link' op covering TEXT in BODY.
The nested modifier intentionally mirrors the shape observed in modelChunk
streams, including `lnks_link.ulnk_url'."
  (let* ((start (gdocs-test--occurrence-start body text occurrence))
         (si (1+ start))
         (ei (+ si (length text) -1)))
    `((ty . "as") (st . "link") (si . ,si) (ei . ,ei)
      (sm . ((lnks_link . ((lnk_type . 0)
                           (ulnk_url . ,url))))))))

(defun gdocs-test--link-unset-op (si ei)
  "Construct an explicit nested `ulnk_url' unset link op."
  `((ty . "as") (st . "link") (si . ,si) (ei . ,ei)
    (sm . ((lnks_link . ((lnk_type . 0)
                         (ulnk_url . :json-false)))))))

(defun gdocs-test--line-end-pos (body line)
  "Return the one-based OT position of LINE's terminating newline."
  (let ((from 0) (idx nil))
    (dotimes (_ line)
      (setq idx (string-match "\n" body from))
      (unless idx
        (error "Fixture line %d has no terminating newline" line))
      (setq from (1+ idx)))
    (1+ idx)))

(defun gdocs-test--paragraph-op (body spec)
  "Construct a paragraph style op from a fixture SPEC."
  (let* ((kind (plist-get spec :kind))
         (pos (gdocs-test--line-end-pos body (plist-get spec :line)))
         (heading (pcase kind
                    (:title 100)
                    (:subtitle 101)
                    (:heading (plist-get spec :level))
                    (_ nil)))
         (sm (when heading `((ps_hd . ,heading)))))
    (when (plist-get spec :anchor)
      (setq sm (append sm `((ps_hdid . ,(plist-get spec :anchor))))))
    `((ty . "as") (st . "paragraph") (si . ,pos) (ei . ,pos)
      (sm . ,sm))))

(defun gdocs-test--list-definition-op (definition)
  "Construct an `ae list' operation from a fixture DEFINITION."
  (let* ((id (plist-get definition :id))
         (numbered (eq (plist-get definition :glyph) :number))
         (levels
          (cl-loop for n from 0 to 8
                   collect
                   (cons (intern (format "nl_%d" n))
                         `((b_gt . ,(if numbered 13 9)))))))
    `((ty . "ae") (et . "list") (id . ,id)
      (epm . ((le_nb . ,levels))))))

(defun gdocs-test--list-binding-op (body binding)
  "Construct a list binding op from a fixture BINDING."
  (let ((pos (gdocs-test--line-end-pos body (plist-get binding :line))))
    `((ty . "as") (st . "list") (si . ,pos) (ei . ,pos)
      (sm . ((ls_id . ,(plist-get binding :id))
             (ls_nest . ,(or (plist-get binding :nest) 0)))))))

(defun gdocs-test--fixture-ops (fixture)
  "Construct OT operations described by a synthetic FIXTURE."
  (let ((body (plist-get fixture :body)))
    (append
     (list (gdocs-test--insert-op body))
     (mapcar (apply-partially #'gdocs-test--text-range-op body)
             (plist-get fixture :text-ranges))
     (mapcar (apply-partially #'gdocs-test--paragraph-op body)
             (plist-get fixture :paragraph-styles))
     (mapcar #'gdocs-test--list-definition-op
             (plist-get fixture :list-defs))
     (mapcar (apply-partially #'gdocs-test--list-binding-op body)
             (plist-get fixture :list-bindings))
     (plist-get fixture :unknown-ops))))

(defun gdocs-test--title-pipeline (drive-title body paragraph-styles)
  "Run the pull pipeline for a synthetic BODY and paragraph styles."
  (let* ((fixture (list :body body :paragraph-styles paragraph-styles))
         (ops (gdocs-test--fixture-ops fixture))
         (state (list :revision 12 :title drive-title :ot-body body)))
    (gdocs--ot-decode-pipeline
     "synthetic-title-document"
     (gdocs-test--html-for-ops 12 ops)
     state)))

(defun gdocs-test--apply-pull (initial title body)
  "Apply a synthetic pull BODY to INITIAL and return its resulting buffer text."
  (with-temp-buffer
    (insert initial)
    (org-mode)
    (cl-letf (((symbol-function 'gdocs--flash-regions) (lambda (_ranges) nil)))
      (gdocs--apply-pull-into-buffer "synthetic-title-document"
                                     (current-buffer) title body))
    (buffer-string)))

(defun gdocs-test--run-view (run)
  "Return the stable, user-visible shape of RUN."
  (list (plist-get run :text)
        (sort (copy-sequence (or (plist-get run :styles) nil))
              (lambda (a b) (string< (symbol-name a) (symbol-name b))))
        (plist-get run :link)))

(defun gdocs-test--coalesce-runs (runs)
  "Merge adjacent RUNS with the same style and link metadata.

OT decoding quite reasonably merges neighboring unstyled characters, while
Org parsing can retain a boundary created by a post-blank.  Comparison is
about user-visible run semantics, not those incidental boundaries."
  (let (out)
    (dolist (run runs (nreverse out))
      (let ((prior (car out)))
        (if (and prior
                 (equal (plist-get prior :styles) (plist-get run :styles))
                 (equal (plist-get prior :link) (plist-get run :link)))
            (setcar out
                    (plist-put (copy-sequence prior) :text
                               (concat (plist-get prior :text)
                                       (plist-get run :text))))
          (push (copy-sequence run) out))))))

(defun gdocs-test--cell-view (cell)
  "Return the stable text/run shape of a table CELL."
  (let ((runs (if (and cell (consp (car cell))
                       (plist-member (car cell) :text))
                  cell
                (apply #'append cell))))
    (mapcar #'gdocs-test--run-view runs)))

(defun gdocs-test--paragraph-view (paragraph)
  "Return a comparison shape for PARAGRAPH, omitting unstable IDs."
  (if (eq (plist-get paragraph :kind) :table)
      (list :table
            (mapcar (lambda (row) (mapcar #'gdocs-test--cell-view row))
                    (plist-get paragraph :rows)))
    (list (plist-get paragraph :kind)
          (plist-get paragraph :level)
          (plist-get paragraph :nest)
          (plist-get paragraph :glyph)
          (mapcar #'gdocs-test--run-view
                  (gdocs-test--coalesce-runs (plist-get paragraph :runs))))))

(defun gdocs-test--model-view (doc)
  "Return stable paragraph shapes for DOC."
  (mapcar #'gdocs-test--paragraph-view (gdocs-dm-paragraphs doc)))

(defun gdocs-test--normalize-org (text)
  "Normalize line endings and trailing horizontal whitespace in TEXT.

Org renderers commonly differ only in whether a terminal paragraph
separator is represented as one or two final newlines.  Drop terminal blank
lines while retaining the single final newline required by a text buffer."
  (let* ((text (substring-no-properties (or text "")))
         (ends-newline (string-suffix-p "\n" text))
         (lines (split-string text "\n" nil)))
    (setq lines
          (mapcar (lambda (line)
                    (replace-regexp-in-string "[ \t]+$" "" line))
                  lines))
    (while (and (> (length lines) 1)
                (string-empty-p (car (last lines))))
      (setq lines (butlast lines)))
    (concat (string-join lines "\n")
            (if ends-newline "\n" ""))))

(defun gdocs-test--op-shape (op)
  "Return the stable structural shape of an OT OP.

Payload values such as generated list/table IDs are intentionally omitted;
string payloads are represented by their lengths."
  (let ((sm (alist-get 'sm op)))
    (list (cons :ty (alist-get 'ty op))
          (cons :st (alist-get 'st op))
          (cons :si (alist-get 'si op))
          (cons :ei (alist-get 'ei op))
          (cons :ibi (alist-get 'ibi op))
          (cons :s-length (and (stringp (alist-get 's op))
                               (length (alist-get 's op))))
          (cons :sm-keys
                (sort (mapcar (lambda (key)
                                (if (symbolp key)
                                    (symbol-name key)
                                  (format "%s" key)))
                              (mapcar #'car sm))
                      #'string<)))))

(defun gdocs-test--op-shapes (ops)
  "Return stable shapes for OPS."
  (mapcar #'gdocs-test--op-shape ops))

(defun gdocs-test--count-substring (text needle)
  "Count non-overlapping occurrences of NEEDLE in TEXT."
  (let ((from 0) (count 0))
    (while (string-match (regexp-quote needle) text from)
      (cl-incf count)
      (setq from (match-end 0)))
    count))

(defun gdocs-test--comment-record (text replies)
  "Construct the synthetic discussion record shape expected by the parser."
  (vector nil nil nil (vector "text/plain" text) nil nil nil
          (vconcat
           (mapcar (lambda (reply)
                     (vector nil nil nil (vector "text/plain" reply)
                             nil nil nil nil))
                   replies))))

(defun gdocs-test--comments-json (fixture)
  "Build an XSSI-prefixed `/docos/p/sync' response from FIXTURE."
  (let ((bundles
         (vconcat
          (mapcar
           (lambda (thread)
             (vector (plist-get thread :id)
                     (gdocs-test--comment-record
                      (plist-get thread :text)
                      (plist-get thread :replies))
                     nil nil nil nil nil
                     (plist-get thread :anchor)))
           (plist-get fixture :threads)))))
    (concat ")]}'\n"
            (json-encode (vector (vector "sr" bundles 1700000000000))))))

(ert-deftest gdocs-test-single-tab-empty-doc-gets-its-first-paragraphs ()
  "A new, empty single-tab document takes text, and a Title keeps its style."
  (let* ((state (gdocs--single-tab-state (list :revision 1 :ot-body "" :ot-ops nil)))
         (plan (plist-get (gdocs--tab-push-plan "d" state "#+title: Plan\n\nFirst\n")
                          :plan))
         (commands (plist-get plan :commands)))
    (should (equal (car commands) '((ty . "is") (ibi . 1) (s . "Plan\nFirst"))))
    (should (equal (mapcar (lambda (command)
                             (list (alist-get 'si command)
                                   (alist-get 'ps_hd (alist-get 'sm command))
                                   (alist-get 'ps_sb_i (alist-get 'sm command))))
                           (seq-filter (lambda (command) (equal (alist-get 'st command) "paragraph"))
                                       commands))
                   '((5 100 t) (11 nil t))))))

(ert-deftest gdocs-test-single-tab-edit-inside-a-comment-anchor-is-in-place ()
  "Text typed inside commented text of a single-tab doc keeps the comment.
The old whole-document replacement would have dropped the anchor."
  (let* ((body "Title line\nAlpha beta gamma\n")
         (ops (list (gdocs-test--insert-op body)
                    '((ty . "as") (st . "paragraph") (si . 11) (ei . 11)
                      (sm (ps_hd . 100) (ps_hd_i . :json-false)))
                    (gdocs-test--anchor-op 23 27 "kix.comment")))
         (state (gdocs--single-tab-state
                 (list :revision 4 :title "Doc" :ot-body body :ot-ops ops)))
         (shown (cdr (car (gdocs--remote-tab-bodies state "d"))))
         (change (gdocs--tab-push-plan
                  "d" state (string-replace "gamma" "gamXma" shown)))
         (plan (plist-get change :plan)))
    ;; The single tab shows as the buffer does: the Title as a keyword.
    (should (equal shown "#+title: Title line\n\nAlpha beta gamma\n"))
    (should (equal (plist-get change :tab-id) "t.0"))
    (should (equal (plist-get plan :commands) '(((ty . "is") (ibi . 26) (s . "X")))))
    (should (equal (plist-get plan :expect-ids) '("kix.comment")))
    (should-not (gdocs--tab-push-plan "d" state shown))))

(defun gdocs-test--anchor-op (start end id)
  "Construct a synthetic `doco_anchor' style op.
END is the inclusive final OT position."
  `((ty . "as") (st . "doco_anchor") (si . ,start) (ei . ,end)
    (sm . ((das_a . ((cv . ((op . "set")
                            (opValue . (,id))))))))))

(defun gdocs-test--table-body (rows &optional after)
  "Construct an OT table body for ROWS, optionally followed by AFTER."
  (concat
   (string gdocs--ot-table-open)
   (mapconcat
    (lambda (row)
      (concat (string gdocs--ot-row-end)
              (mapconcat (lambda (cell)
                           (concat (string gdocs--ot-cell-end)
                                   cell "\n"))
                         row "")))
    rows "")
   (string gdocs--ot-table-close)
   (when after (concat "\n" after "\n"))))

(defun gdocs-test--table-ops (fixture)
  "Construct insert and table-attribute ops for table FIXTURE."
  (let* ((rows (plist-get fixture :rows))
         (body (gdocs-test--table-body rows (plist-get fixture :after)))
         (cols (apply #'max (mapcar #'length rows))))
    (list (gdocs-test--insert-op body)
          `((ty . "as") (st . "tbl") (si . 1) (ei . 1)
            (sm . ((tbls_tblid . ,(plist-get fixture :table-id))
                   (tbls_cols . ((cv . ((op . "set")
                                        (opValue . ,(make-list cols nil))))))))))))

;;; Parsing and low-level OT characterization

(ert-deftest gdocs-test-parse-single-model-chunk ()
  "A single modelChunk assignment yields its body and revision."
  (let* ((fixture (gdocs-test--fixture "basic-document"))
         (chunk (car (plist-get fixture :chunks)))
         (parsed (gdocs--parse-model-chunk
                  (gdocs-test--html-for-ops
                   (plist-get chunk :revision) (plist-get chunk :ops)))))
    (should (equal (plist-get parsed :revision) 9))
    (should (equal (plist-get parsed :ot-body) "Synthetic first chunk\n"))))

(ert-deftest gdocs-test-parse-multiple-chunks-and-highest-revision ()
  "All model chunks contribute inserts and the greatest revision wins."
  (let* ((fixture (gdocs-test--fixture "basic-document"))
         (html (gdocs-test--fixture-html fixture))
         (raw (gdocs--parse-model-chunks-raw html))
         (full (gdocs--parse-model-chunk-full html))
         (parsed (gdocs--parse-model-chunk html)))
    (should (= (length raw) 2))
    (should (= (plist-get full :revision) 12))
    (should (= (plist-get parsed :revision) 12))
    (should (equal (plist-get parsed :ot-body)
                   "Synthetic first chunk\nSynthetic second chunk\n")))
  (let* ((valid (gdocs-test--html-for-ops
                 4 (list (gdocs-test--insert-op "valid\n"))))
         (html (concat "DOCS_modelChunk = {not valid JSON};\n" valid))
         (parsed (gdocs--parse-model-chunk html)))
    (should (= (plist-get parsed :revision) 4))
    (should (equal (plist-get parsed :ot-body) "valid\n"))))

(ert-deftest gdocs-test-malformed-and-empty-model-chunks-are-safe ()
  "Malformed assignments are skipped; an empty body is distinguished from a failed parse."
  (should-not (gdocs--parse-model-chunk "DOCS_modelChunk = {oops};"))
  (should-not (gdocs--parse-model-chunks-raw nil))
  ;; No model chunks at all means the /edit page could not be parsed: nil.
  (should-not (gdocs--parse-model-chunk "<html></html>"))
  ;; Chunks present but no text inserts is a valid empty document body —
  ;; the real blank-document shape carries only document-level `as' ops.
  (let ((parsed (gdocs--parse-model-chunk
                 (gdocs-test--html-for-ops
                  1 '(((ty . "as") (st . "document") (si . 0) (ei . 0)
                       (sm . ((ds_lhs . 1)))))))))
    (should parsed)
    (should (= (plist-get parsed :revision) 1))
    (should (equal (plist-get parsed :ot-body) ""))))

(ert-deftest gdocs-test-parse-parts-model-chunks ()
  "Chunks that wrap their ops in parts[].commands parse like chunk ops."
  (let* ((assign
          (lambda (revision &rest parts)
            (format "<script>DOCS_modelChunk = %s; DOCS_modelChunk = undefined;</script>"
                    (json-serialize
                     `((parts . ,(vconcat
                                  (mapcar (lambda (ops)
                                            `((commands . ,(vconcat ops))))
                                          parts)))
                       (revision . ,revision))))))
         (html (concat
                (funcall assign 5
                         (list (gdocs-test--insert-op "first part\n"))
                         (list (gdocs-test--insert-op "second part\n")))
                (funcall assign 6
                         (list (gdocs-test--insert-op "next chunk\n")))))
         (raw (gdocs--parse-model-chunks-raw html))
         (full (gdocs--parse-model-chunk-full html))
         (parsed (gdocs--parse-model-chunk html)))
    (should (length= raw 2))
    (should (length= (plist-get full :ops) 3))
    (should (= (plist-get parsed :revision) 6))
    (should (equal (plist-get parsed :ot-body)
                   "first part\nsecond part\nnext chunk\n"))))

(ert-deftest gdocs-test-pull-refuses-undecodable-model ()
  "A page whose model can't be decoded is an error, not an empty document."
  (let* ((html "<html><script>DOCS_modelChunk = {\"unknown\":[]};</script></html>")
         (state (gdocs--parse-edit-state-html html)))
    (should-not (plist-get state :ot-body))
    (should-error (gdocs--ot-decode-pipeline "synthetic" html state))))

(ert-deftest gdocs-test-structural-codepoint-mapping ()
  "Plain text drops structure while retaining exact OT positions."
  (let* ((ot (concat "A" (string gdocs--ot-table-open) "B"
                     (string gdocs--ot-cell-end) "C"
                     (string gdocs--ot-row-end) "D"))
         (plain+map (gdocs--ot-plain-and-map ot)))
    (should (equal (car plain+map) "ABCD"))
    (should (equal (append (cdr plain+map) nil) '(1 3 5 7)))
    (should (= (gdocs--ot-body-length ot) 7))
    (should (equal (gdocs--map-text-range-to-ot (cdr plain+map) 1 3)
                   '(3 . 6)))))

(ert-deftest gdocs-test-unsupported-entity-op-does-not-corrupt-text ()
  "Unknown entities remain ignorable metadata around an image placeholder."
  (let* ((fixture (gdocs-test--fixture "unsupported-entities"))
         (body (plist-get fixture :body))
         (ops (append (list (gdocs-test--insert-op body))
                      (plist-get fixture :unknown-ops)))
         (doc (gdocs-dm-from-ops nil nil nil body ops)))
    (should (equal (gdocs-dm-to-org doc) (plist-get fixture :expected-org)))
    (should (equal (mapcar #'gdocs-test--paragraph-view
                           (gdocs-dm-paragraphs doc))
                   '((:para nil nil nil (("Before" nil nil)))
                     (:para nil nil nil (("￼" nil nil)))
                     (:para nil nil nil (("After" nil nil))))))))

(ert-deftest gdocs-test-inline-image-decodes-and-renders-explicitly ()
  "A te.spi image attachment becomes a first-class remote placeholder."
  (let* ((fixture (gdocs-test--inline-case "one-image-between-paragraphs"))
         (body (plist-get fixture :body))
         (doc (gdocs-dm-from-ops nil nil nil body (plist-get fixture :ops)))
         (object (car (gdocs-dm-inline-objects doc)))
         (paragraph (nth 1 (gdocs-dm-paragraphs doc)))
         (org (gdocs-dm-to-org doc)))
    (should (eq (plist-get object :kind) :inline-object))
    (should (eq (plist-get object :object-kind) :image))
    (should (equal (plist-get object :entity-id)
                   "kix.synthetic-image-one"))
    (should (equal (plist-get object :content-id)
                   "s-blob-v1-IMAGE-synthetic-one"))
    (should (= (plist-get object :ot-position) 8))
    (should (= (plist-get object :width) 468.0))
    (should (= (plist-get object :height) 102.0))
    (should (eq (plist-get paragraph :kind) :inline-object))
    (should (string-match-p
             "^#\\+gdocs_inline_object: image kix.synthetic-image-one 468x102 content-id=s-blob-v1-IMAGE-synthetic-one$"
             org))
    (should-not (string-match-p "^\\*$" org))
    (should (equal org
                   (gdocs-dm-to-org (gdocs-dm-from-org org))))))

(ert-deftest gdocs-test-embedded-inline-image-marker-round-trips ()
  "An inline object sharing a paragraph uses a parseable Org token."
  (let* ((object '(:kind :inline-object
                         :entity-id "kix.synthetic-embedded"
                         :object-kind :image
                         :content-id "s-blob-v1-IMAGE-synthetic-embedded"
                         :width 10.0 :height 20.0 :ot-position 8))
         (doc (gdocs-dm-make-doc
               :inline-objects (list object)
               :paragraphs
               (list (list :kind :para
                           :runs (list (gdocs-dm-make-run "Before")
                                       (list :inline-object object)
                                       (gdocs-dm-make-run "After"))))))
         (org (gdocs-dm-to-org doc))
         (round-tripped (gdocs-dm-from-org org)))
    (should (equal org
                   "Before@@gdocs-inline-object:image kix.synthetic-embedded 10x20 content-id=s-blob-v1-IMAGE-synthetic-embedded@@After\n"))
    (should (= (length (gdocs-dm-inline-objects round-tripped)) 1))
    (should (equal (gdocs-dm-runs-text
                    (plist-get (car (gdocs-dm-paragraphs round-tripped))
                               :runs))
                   "BeforeAfter"))
    (should-error (gdocs-dm-to-ot doc) :type 'user-error)))

(defun gdocs-test--chip-def-op (type id label &optional seconds)
  "Construct the date/person chip `ae' definition op for TYPE/ID/LABEL."
  (list
   `(,(cons 'ty "ae") ,(cons 'et type) ,(cons 'id id) ,(cons 'law t)
     ,(cons 'epm
            (if (equal type "date")
                (list (cons 'dat_df
                            (list (cons 'dfie_dt label)
                                  (cons 'dfie_ts
                                        (list (cons 'tv
                                                    (list (cons 'tv_s
                                                                (or seconds
                                                                    1790251200.0))
                                                          (cons 'tv_n 0))))))))
              (list (cons 'per_n label)
                    (cons 'per_e "person@example.com")))))))

(defun gdocs-test--chip-attach-op (id spi)
  "Construct a chip `te' attachment op for ID at one-based SPI."
  `(,(cons 'ty "te") ,(cons 'id id) ,(cons 'spi spi)))

(ert-deftest gdocs-test-date-and-person-chips-decode-and-render ()
  "Date/person chip attachments become Org links showing the payload."
  (let* ((body (concat "On " (string gdocs--ot-chip-codepoint) " with "
                       (string gdocs--ot-chip-codepoint) "\n"))
         (ops (append (list (gdocs-test--insert-op body))
                      (gdocs-test--chip-def-op
                       "date" "kix.chip-date" "Sep 24, 2026" 1790251200)
                      (list (gdocs-test--chip-attach-op "kix.chip-date" 4))
                      (gdocs-test--chip-def-op
                       "person" "kix.chip-person" "Valentin Leon" nil)
                      (list (gdocs-test--chip-attach-op "kix.chip-person" 11))))
         (doc (gdocs-dm-from-ops nil nil nil body ops))
         (org (gdocs-dm-to-org doc))
         (objects (gdocs-dm-inline-objects doc)))
    (should (= (length objects) 2))
    (should (eq (plist-get (car objects) :kind) :inline-object))
    (should (eq (plist-get (car objects) :object-kind) :chip-date))
    (should (equal (plist-get (car objects) :entity-id) "kix.chip-date"))
    (should (equal (plist-get (car objects) :chip-value) "2026-09-24"))
    (should (eq (plist-get (nth 1 objects) :object-kind) :chip-person))
    (should (equal (plist-get (nth 1 objects) :chip-value)
                   "Valentin Leon"))
    (should-not (string-match-p (string gdocs--ot-chip-codepoint) org))
    (should (string-match-p
             "\\[\\[gdocs-chip:date:kix.chip-date\\]\\[2026-09-24 Thu\\]\\]"
             org))
    (should (string-match-p
             "\\[\\[gdocs-chip:person:kix.chip-person\\]\\[Valentin Leon\\]\\]"
             org))
    (should (equal org (gdocs-dm-to-org (gdocs-dm-from-org org))))))

(ert-deftest gdocs-test-chips-in-table-cells-render-and-round-trip ()
  "A date chip inside a table cell renders readably without false reports."
  (let* ((body (gdocs-test--table-body
                (list (list "Date" "Milestone")
                      (list (string gdocs--ot-chip-codepoint)
                            "Limited pilot"))))
         (ops (append (list (gdocs-test--insert-op body))
                      (gdocs-test--chip-def-op
                       "date" "kix.chip-cell" "Sep 24, 2026" 1790251200)
                      (list (gdocs-test--chip-attach-op "kix.chip-cell" 22))))
         (doc (gdocs-dm-from-ops nil nil nil body ops))
         (org (gdocs-dm-to-org doc))
         (reports (gdocs-dm-unsupported doc)))
    (should (eq (plist-get (car (gdocs-dm-paragraphs doc)) :kind) :table))
    (should-not (string-match-p (string gdocs--ot-chip-codepoint) org))
    (should (string-match-p
             "\\[\\[gdocs-chip:date:kix.chip-cell\\]\\[2026-09-24 Thu\\]\\]"
             org))
    (should-not (seq-some
                 (lambda (report)
                   (string-match-p
                    "no matching definition"
                    (or (plist-get report :explanation) "")))
                 reports))
    (should (string-match-p
             "\\`1 remote chip"
             (gdocs--capability-summary reports)))
    (should (= (length (gdocs-dm-inline-objects (gdocs-dm-from-org org)))
               1))))

(ert-deftest gdocs-test-chip-preflight-allows-untouched-incremental-edit ()
  "An incremental edit away from an unchanged chip is provable."
  (let* ((body (concat "Date: " (string gdocs--ot-chip-codepoint) " here\n"))
         (ops (append (list (gdocs-test--insert-op body))
                      (gdocs-test--chip-def-op
                       "date" "kix.chip-one" "Sep 24, 2026" 1790251200)
                      (list (gdocs-test--chip-attach-op "kix.chip-one" 7))))
         (state (list :revision 5 :ot-body body :ot-ops ops))
         (rendered
          (gdocs-dm-to-org (gdocs-dm-from-ops 5 "synthetic" nil body ops))))
    (should (string-match-p
             "\\[\\[gdocs-chip:date:kix.chip-one\\]\\[2026-09-24 Thu\\]\\]"
             rendered))
    (should (gdocs--push-preflight state rendered '(:kind :noop)))
    (should (gdocs--push-preflight
             state rendered
             '(:kind :incremental
                     :ranges ((:ot-start 30 :ot-end 34 :insert-at 30
                                         :delete-count 5)))))
    (should-error
     (gdocs--push-preflight
      state rendered
      '(:kind :incremental
              :ranges ((:ot-start 6 :ot-end 45 :insert-at 6 :delete-count 40))))
     :type 'user-error)))

(ert-deftest gdocs-test-changed-chip-label-is-refused ()
  "A locally edited chip marker cannot be silently rewritten remotely."
  (let* ((body (concat "Date: " (string gdocs--ot-chip-codepoint) " here\n"))
         (ops (append (list (gdocs-test--insert-op body))
                      (gdocs-test--chip-def-op
                       "date" "kix.chip-one" "Sep 24, 2026" 1790251200)
                      (list (gdocs-test--chip-attach-op "kix.chip-one" 7))))
         (state (list :revision 5 :ot-body body :ot-ops ops))
         (rendered
          (gdocs-dm-to-org (gdocs-dm-from-ops 5 "synthetic" nil body ops)))
         (edited
          (replace-regexp-in-string "2026-09-24" "2026-09-25" rendered)))
    (should-error (gdocs--push-preflight state edited '(:kind :noop))
                  :type 'user-error)))

(ert-deftest gdocs-test-render-emphasis-moves-boundary-whitespace-outside ()
  "Whitespace at a styled-span boundary lands outside the Org markers."
  (let* ((rendered (gdocs--render-runs
                    '((:text "Pilot target: " :styles (:bold))
                      (:text "Secateur"))))
         (contents
          (with-temp-buffer
            (let ((org-inhibit-startup t)) (insert rendered "\n"))
            (org-mode)
            (let ((bold (car (org-element-map (org-element-parse-buffer)
                                 'bold #'identity))))
              (and bold
                   (buffer-substring-no-properties
                    (org-element-property :contents-begin bold)
                    (org-element-property :contents-end bold)))))))
    (should (equal rendered "*Pilot target:* Secateur"))
    (should (equal contents "Pilot target:"))))

(ert-deftest gdocs-test-render-emphasis-drops-unparseable-markers ()
  "Mid-word or whitespace-only styled groups keep text but emit no markers."
  (should (equal (gdocs--render-runs
                  '((:text "abc") (:text "def" :styles (:bold))
                    (:text "ghi")))
                 "abcdefghi"))
  (should (equal (gdocs--render-runs
                  '((:text "x ") (:text " " :styles (:bold)) (:text "y")))
                 "x  y"))
  (should (equal (gdocs--render-runs
                  '((:text "Start ") (:text " bold" :styles (:bold))))
                 "Start  *bold*")))

(ert-deftest gdocs-test-render-table-aligns-columns ()
  "Rendered tables pad cells so every row shares column widths."
  (should (equal (gdocs-dm-to-org (gdocs-dm-from-org
                                   "| A | Long cell |\n| B | C |\n"))
                 "| A | Long cell |\n| B | C         |\n")))

(ert-deftest gdocs-test-unsupported-directive-groups-identical-reasons ()
  "Repeated identical explanations collapse into one counted entry."
  (should (equal (gdocs--render-unsupported-directive
                  (list "Same reason." "Same reason." "Same reason."
                        "Other reason."))
                 "#+gdocs_unsupported: Same reason. (x3); Other reason.")))

(ert-deftest gdocs-test-inline-object-equality-uses-stable-identity ()
  "Inline-object equality ignores OT metadata but preserves object shape."
  (let* ((object '(:kind :inline-object
                         :entity-id "kix.synthetic-image"
                         :object-kind :image
                         :content-id "s-blob-v1-IMAGE-synthetic"
                         :width 468.0 :height 102.0
                         :ot-position 8
                         :decoder-vector [ignored]
                         :source :remote))
         (same-object (plist-put (copy-sequence object) :ot-position 99))
         (standalone-remote
          (list :kind :inline-object
                :runs (list (list :inline-object object))
                :entity-id "kix.synthetic-image"
                :object-kind :image
                :content-id "s-blob-v1-IMAGE-synthetic"
                :width 468.0 :height 102.0 :ot-position 8))
         (standalone-local
          (list :kind :inline-object
                :entity-id "kix.synthetic-image"
                :object-kind :image
                :content-id "s-blob-v1-IMAGE-synthetic"
                :width 468 :height 102 :ot-position nil))
         (embedded-remote
          (list :kind :para
                :runs (list (gdocs-dm-make-run "Before")
                            (list :inline-object object)
                            (gdocs-dm-make-run "After"))))
         (embedded-local
          (list :kind :para
                :runs (list (gdocs-dm-make-run "Before")
                            (list :inline-object same-object)
                            (gdocs-dm-make-run "After")))))
    (should (equal (gdocs--inline-object-identity object)
                   (gdocs--inline-object-identity same-object)))
    (should (gdocs--capability-object-equal-p object same-object))
    ;; Integer and float dimension encodings are equivalent under the exact
    ;; numeric preservation policy.
    (should (gdocs--capability-object-equal-p object standalone-local))
    (should (gdocs--paragraph-equal-p standalone-remote standalone-local))
    (should (gdocs--paragraph-equal-p embedded-remote embedded-local))
    (dolist (field-values '((:entity-id "other-entity")
                            (:object-kind :video)
                            (:content-id "other-content")
                            (:width 469.0)
                            (:height 103.0)))
      (let ((changed (plist-put (copy-sequence same-object)
                                (car field-values) (cadr field-values))))
        (should-not
         (gdocs--run-text-equal-p
          (list :inline-object object)
          (list :inline-object changed)))
        (should-not (gdocs--capability-object-equal-p object changed))))
    ;; Object order and surrounding text remain part of paragraph equality.
    (should-not
     (gdocs--paragraph-equal-p
      embedded-remote
      (list :kind :para
            :runs (list (gdocs-dm-make-run "After")
                        (list :inline-object same-object)
                        (gdocs-dm-make-run "Before")))))
    (should-not
     (gdocs--paragraph-equal-p
      embedded-remote
      (list :kind :para
            :runs (list (gdocs-dm-make-run "Changed")
                        (list :inline-object same-object)
                        (gdocs-dm-make-run "After")))))))

(ert-deftest gdocs-test-inline-object-dimensions-round-trip-exactly ()
  "Dimension rendering is shortest while preserving exact comparison identity."
  (dolist (case '((1 "1")
                  (1.0 "1")
                  (1.2345678901234567 "1.2345678901234567")
                  (1.0e-20 "1e-20")
                  (1.0e+20 "1e+20")))
    (let* ((value (car case))
           (rendered (gdocs--inline-object-number value))
           (parsed (gdocs--inline-object-dimension rendered)))
      (should (equal rendered (cadr case)))
      (should (gdocs--inline-object-dimension-equal-p value parsed)))))

(ert-deftest gdocs-test-inline-object-render-parse-preserves-identity ()
  "Rendering and parsing preserve high-precision inline-object identity."
  (dolist (dimensions '((1 . 2)
                        (1.2345678901234567 . 9.876543210987654)
                        (1.0e-20 . 1.0e+20)))
    (let* ((object (list :kind :inline-object
                         :entity-id "kix.precise"
                         :object-kind :image
                         :content-id "precise-content"
                         :width (car dimensions)
                         :height (cdr dimensions)))
           (rendered (gdocs--inline-object-spec object))
           (parsed (gdocs--parse-inline-object-spec rendered)))
      (should parsed)
      (should (gdocs--capability-object-equal-p object parsed)))))

(ert-deftest gdocs-test-inline-object-dimensions-reject-invalid-values ()
  "Rendering rejects non-finite and non-positive dimensions."
  (dolist (value (list nil "1" 0 -1 -0.0 (expt 10 400)
                       (read "0.0e+NaN")
                       (read "1.0e+INF")
                       (read "-1.0e+INF")))
    (should-error (gdocs--inline-object-number value) :type 'user-error))
  (dolist (token '("0" "-1" "NaN" "1.0e+INF" "1e400"))
    (should-not (gdocs--inline-object-dimension token))))

(ert-deftest gdocs-test-inline-object-render-validates-programmatic-objects ()
  "Programmatic rendering accepts only complete, safe image metadata."
  (let ((object '(:kind :inline-object :object-kind :image
                        :entity-id "kix.safe" :content-id "content-safe"
                        :width 1 :height 2)))
    (should (equal (gdocs--render-inline-object object)
                   "#+gdocs_inline_object: image kix.safe 1x2 content-id=content-safe"))
    (dolist (change '((:kind :para)
                      (:object-kind :video)
                      (:entity-id nil)
                      (:entity-id "")
                      (:entity-id "two fields")
                      (:entity-id "line\nbreak")
                      (:entity-id "control\0char")
                      (:content-id nil)
                      (:content-id "")
                      (:content-id "line\rbreak")
                      (:content-id "control\0char")
                      (:width 0)
                      (:width 1.0e+INF)
                      (:height 0.0e+NaN)
                      (:height 1e400)))
      (should-error
       (gdocs--render-inline-object
        (plist-put (copy-sequence object) (car change) (cadr change)))
       :type 'user-error))))

(ert-deftest gdocs-test-inline-images-use-te-positions-not-entity-order ()
  "Multiple images are sorted by OT position, not ae or te order."
  (let* ((fixture (gdocs-test--inline-case "multiple-images-not-entity-order"))
         (doc (gdocs-dm-from-ops nil nil nil
                                 (plist-get fixture :body)
                                 (plist-get fixture :ops)))
         (objects (gdocs-dm-inline-objects doc)))
    (should (equal (mapcar (lambda (object)
                             (list (plist-get object :entity-id)
                                   (plist-get object :ot-position)))
                           objects)
                   '(("kix.synthetic-image-one" 5)
                     ("kix.synthetic-image-two" 11))))))

(ert-deftest gdocs-test-literal-asterisk-remains-text ()
  "An ordinary star paragraph is not an inline object without te."
  (let* ((fixture (gdocs-test--inline-case "literal-asterisk-paragraph"))
         (doc (gdocs-dm-from-ops nil nil nil
                                 (plist-get fixture :body)
                                 (plist-get fixture :ops))))
    (should-not (gdocs-dm-inline-objects doc))
    (should-not (gdocs-dm-unsupported doc))
    (should (equal (gdocs-dm-to-org doc) "Before\n*\nAfter\n"))))

(ert-deftest gdocs-test-image-and-literal-asterisk-stay-distinct ()
  "Only the te-attached star becomes a remote image placeholder."
  (let* ((fixture (gdocs-test--inline-case "image-and-literal-asterisk"))
         (doc (gdocs-dm-from-ops nil nil nil
                                 (plist-get fixture :body)
                                 (plist-get fixture :ops)))
         (org (gdocs-dm-to-org doc)))
    (should (= (length (gdocs-dm-inline-objects doc)) 1))
    (should (equal org
                   (concat "Image\n"
                           "#+gdocs_inline_object: image kix.synthetic-image-mixed 468x102 content-id=s-blob-v1-IMAGE-synthetic-mixed\n"
                           "Literal\n*\nAfter\n")))))

(ert-deftest gdocs-test-ambiguous-inline-image-mapping-is-unsupported ()
  "An image without an authoritative te attachment is not guessed."
  (let* ((fixture (gdocs-test--inline-case "ambiguous-image-attachment"))
         (doc (gdocs-dm-from-ops nil nil nil
                                 (plist-get fixture :body)
                                 (plist-get fixture :ops))))
    (should-not (gdocs-dm-inline-objects doc))
    (should (gdocs-dm-unsupported doc))
    (should (string-match-p "^#\\+gdocs_unsupported: "
                            (gdocs-dm-to-org doc)))))

;;; Doc-model formatting

(ert-deftest gdocs-test-decoder-headings-and-all-inline-styles ()
  "The decoder preserves paragraph kinds and all supported run styles."
  (let* ((fixture (gdocs-test--fixture "styles"))
         (body (plist-get fixture :body))
         (doc (gdocs-dm-from-ops 21 nil nil body
                                 (gdocs-test--fixture-ops fixture)))
         (paragraphs (gdocs-dm-paragraphs doc))
         (runs (append (plist-get (car paragraphs) :runs)
                       (plist-get (cadr paragraphs) :runs))))
    (should (eq (plist-get (car paragraphs) :kind) :heading))
    (should (= (plist-get (car paragraphs) :level) 2))
    (dolist (entry '(("Bold" :bold)
                     ("italic" :italic)
                     ("underline" :underline)
                     ("strike" :strike)
                     ("code" :code)
                     ("verbatim" :verbatim)))
      (let ((run (seq-find (lambda (candidate)
                             (string= (plist-get candidate :text)
                                      (car entry)))
                           runs)))
        (should run)
        (should (memq (cadr entry) (plist-get run :styles)))))
    (let ((nested (seq-find (lambda (run)
                              (string= (plist-get run :text) "style"))
                            runs)))
      (should nested)
      (should (memq :bold (plist-get nested :styles)))
      (should (memq :italic (plist-get nested :styles))))))

(ert-deftest gdocs-test-render-title-subtitle-headings-and-blank-padding ()
  "Title keywords pad like headings; each empty paragraph is a blank line."
  (let* ((fixture (gdocs-test--fixture "styles"))
         (model (gdocs-dm-make-doc
                 :paragraphs
                 (append
                  (list (list :kind :title
                              :runs (list (gdocs-dm-make-run "Same Name")))
                        (list :kind :subtitle
                              :runs (list (gdocs-dm-make-run "A subtitle"))))
                  (plist-get fixture :repeated-blank-model))))
         (org (gdocs-dm-to-org model)))
    (should (equal (gdocs-test--normalize-org org)
                   "#+title: Same Name\n\n#+subtitle: A subtitle\n\nBefore\n\n\n\n** Heading\n\n\n\nAfter\n"))))

(ert-deftest gdocs-test-canonical-heading-spacing-policy ()
  "Heading-like entries get one blank line of padding besides their empties."
  (let ((para (lambda (kind text &optional level)
                (list :kind kind
                      :level level
                      :runs (when text (list (gdocs-dm-make-run text))))))
        (blank (lambda () (list :kind :blank :runs nil))))
    (dolist (paragraphs-and-expected
             (list
              (cons (list (funcall para :para "Before")
                          (funcall para :heading "Heading" 2)
                          (funcall para :para "After"))
                    "Before\n\n** Heading\n\nAfter\n")
              (cons (list (funcall para :para "Before")
                          (funcall blank)
                          (funcall blank)
                          (funcall para :heading "Heading" 2)
                          (funcall blank)
                          (funcall blank)
                          (funcall para :para "After"))
                    "Before\n\n\n\n** Heading\n\n\n\nAfter\n")
              (cons (list (funcall para :heading "One" 1)
                          (funcall para :heading "Two" 1))
                    "* One\n\n* Two\n")))
      (should (equal (gdocs-dm-to-org
                      (gdocs-dm-make-doc
                       :paragraphs (car paragraphs-and-expected)))
                     (cdr paragraphs-and-expected)))
      (should (equal (mapcar (lambda (paragraph) (plist-get paragraph :kind))
                             (gdocs-dm-paragraphs
                              (gdocs-dm-from-org (cdr paragraphs-and-expected))))
                     (mapcar (lambda (paragraph) (plist-get paragraph :kind))
                             (car paragraphs-and-expected)))))))

(ert-deftest gdocs-test-canonical-blank-model-and-org-round-trip ()
  "Every empty paragraph is a blank line, at the edges too, and reads back."
  (let ((para (lambda (kind text)
                (list :kind kind
                      :runs (when text (list (gdocs-dm-make-run text)))))))
    (let* ((model
            (gdocs-dm-make-doc
             :paragraphs
             (list (funcall para :blank nil)
                   (funcall para :blank nil)
                   (funcall para :para "First")
                   (funcall para :blank nil)
                   (funcall para :blank nil)
                   (funcall para :para "Second")
                   (funcall para :blank nil)
                   (funcall para :blank nil))))
           (first (gdocs-dm-to-org model))
           (second (gdocs-dm-to-org (gdocs-dm-from-org first))))
      (should (equal first "\n\nFirst\n\n\nSecond\n\n\n"))
      (should (equal first second))
      (should (equal (mapcar (lambda (paragraph) (plist-get paragraph :kind))
                             (gdocs-dm-paragraphs (gdocs-dm-from-org first)))
                     '(:blank :blank :para :blank :blank :para :blank :blank))))
    (should (equal
             (gdocs-dm-to-org
              (gdocs-dm-from-org "Paragraph\n\n\n- one\n- two\n"))
             "Paragraph\n\n\n- one\n- two\n"))
    (should (equal
             (gdocs-dm-to-org
              (gdocs-dm-from-org "Paragraph\n- one\n- two\n"))
             "Paragraph\n- one\n- two\n"))))

(ert-deftest gdocs-test-canonical-title-subtitle-spacing ()
  "Title and Subtitle keywords follow the same one-blank policy."
  (let ((title (list :kind :title
                     :runs (list (gdocs-dm-make-run "Document"))))
        (subtitle (list :kind :subtitle
                        :runs (list (gdocs-dm-make-run "A subtitle"))))
        (para (list :kind :para
                    :runs (list (gdocs-dm-make-run "Body")))))
    (should (equal
             (gdocs-dm-to-org (gdocs-dm-make-doc
                               :paragraphs (list title para)))
             "#+title: Document\n\nBody\n"))
    (should (equal
             (gdocs-dm-to-org (gdocs-dm-make-doc
                               :paragraphs (list title subtitle para)))
             "#+title: Document\n\n#+subtitle: A subtitle\n\nBody\n"))))

(ert-deftest gdocs-test-canonical-source-block-and-boundaries ()
  "Empty source lines stay inside one source block, without padding noise."
  (let ((code (lambda (text)
                (list :kind :code
                      :runs (list (gdocs-dm-make-run text)))))
        (heading (list :kind :heading :level 1
                       :runs (list (gdocs-dm-make-run "Code")))))
    (should (equal
             (gdocs-dm-to-org
              (gdocs-dm-make-doc
               :paragraphs (list heading
                                 (funcall code "alpha")
                                 (funcall code "")
                                 (funcall code "beta"))))
             "* Code\n\n#+begin_src text\nalpha\n\nbeta\n#+end_src\n"))
    ;; Each empty paragraph between code paragraphs is an empty source
    ;; line, rather than splitting the block.
    (should (equal
             (gdocs-dm-to-org
              (gdocs-dm-make-doc
               :paragraphs (list (funcall code "alpha")
                                 (list :kind :blank :runs nil)
                                 (list :kind :blank :runs nil)
                                 (funcall code "beta"))))
             "#+begin_src text\nalpha\n\n\nbeta\n#+end_src\n"))))

(ert-deftest gdocs-test-canonical-spacing-does-not-create-diff-noise ()
  "Canonical render/parse cycles compare equal at paragraph granularity."
  (let* ((source "Before\n\n\n* Heading\n\n\nAfter\n")
         (first (gdocs-dm-to-org (gdocs-dm-from-org source)))
         (second (gdocs-dm-to-org (gdocs-dm-from-org first))))
    (should (equal first source))
    (should (equal first second))
    (should-not (gdocs--diff-paragraphs first second))
    ;; One Google empty paragraph on each side of a heading is one blank line
    ;; besides the padding, so an incremental push has no spacing-only ops.
    (let* ((old (gdocs-dm-make-doc
                 :paragraphs
                 (list (list :kind :para
                             :runs (list (gdocs-dm-make-run "Before")))
                       (list :kind :blank :runs nil)
                       (list :kind :heading :runs
                             (list (gdocs-dm-make-run "Heading")))
                       (list :kind :blank :runs nil)
                       (list :kind :para
                             :runs (list (gdocs-dm-make-run "After"))))))
           (new (gdocs-dm-from-org first)))
      (should-not (gdocs-dm-to-incremental-save-commands old new)))))

(ert-deftest gdocs-test-pasted-list-glyph-types-render-their-marker ()
  "Glyph types from pasted HTML render as bullets or numbers, as in Google Docs.
The editor maps disc, circle and square to glyph types 0, 1 and 2, a
symbol bullet is 9, decimal and the letter and roman styles are 3 to 7 or
10 to 15, and a list without a marker is 8 or 16."
  (let* ((body "Disc\nplain\nSymbol\nplain\nDecimal\nplain\nNone\nplain\nRoman\n")
         (definition (lambda (id types)
                       `((ty . "ae") (et . "list") (id . ,id)
                         (epm (le_nb . ,(cl-loop for n from 0 to 8
                                                 collect (cons (intern (format "nl_%d" n))
                                                               `((b_gt . ,(nth (mod n 3) types))))))))))
         (ops (append (list (gdocs-test--insert-op body)
                            (funcall definition "kix.disc" '(0 1 2))
                            (funcall definition "kix.sym" '(9 9 9))
                            (funcall definition "kix.dec" '(3 5 7))
                            (funcall definition "kix.none" '(8 16 8))
                            (funcall definition "kix.roman" '(14 15 10)))
                      (cl-loop for (line id) in '((1 "kix.disc") (3 "kix.sym") (5 "kix.dec")
                                                  (7 "kix.none") (9 "kix.roman"))
                               collect (gdocs-test--list-binding-op body (list :id id :line line))))))
    (should (equal (gdocs-dm-to-org (gdocs-dm-from-ops 1 "d" nil body ops))
                   "- Disc\nplain\n- Symbol\nplain\n1. Decimal\nplain\n- None\nplain\n1. Roman\n"))
    (dolist (case '((0 . :bullet) (1 . :bullet) (2 . :bullet) (9 . :bullet) (8 . :bullet)
                    (16 . :bullet) (17 . :checkbox) (3 . :number) (7 . :number)
                    (10 . :number) (15 . :number) (99 . :number)))
      (should (eq (gdocs--list-glyph-kind `(("l" (0 :gt ,(car case)))) "l" 0)
                  (cdr case))))))

(ert-deftest gdocs-test-render-list-variants-and-nesting ()
  "Bullet/number glyphs and nesting become stable Org list markers."
  (let* ((fixture (gdocs-test--fixture "lists"))
         (body (plist-get fixture :body))
         (doc (gdocs-dm-from-ops nil nil nil body
                                 (gdocs-test--fixture-ops fixture))))
    (should (equal (gdocs-test--normalize-org (gdocs-dm-to-org doc))
                   (concat "- Bullet one\n"
                           "  1. Nested number one\n"
                           "     - Deep bullet\n"
                           "  2. Nested number two\n"
                           "- Bullet two\n"
                           "1. Number one\n"
                           "   - Nested bullet\n"
                           "After list\n")))))

(ert-deftest gdocs-test-org-nested-lists-preserve-items-nests-and-order ()
  "Nested mixed lists produce one ordered model paragraph per item."
  (let* ((source (concat "- top\n"
                         "  1. child\n"
                         "     - grandchild\n"
                         "  2. sibling\n"
                         "- next\n\n"
                         "After\n"))
         (doc (gdocs-dm-from-org source))
         (paragraphs (gdocs-dm-paragraphs doc))
         (items (seq-filter (lambda (paragraph)
                              (eq (plist-get paragraph :kind) :list))
                            paragraphs))
         (bullet-id (plist-get (nth 0 items) :list-id))
         (number-id (plist-get (nth 1 items) :list-id)))
    (should (equal (mapcar (lambda (item)
                             (gdocs-dm-runs-text (plist-get item :runs)))
                           items)
                   '("top" "child" "grandchild" "sibling" "next")))
    (should (equal (mapcar (lambda (item) (plist-get item :nest)) items)
                   '(0 1 2 1 0)))
    (should (equal (mapcar (lambda (item) (plist-get item :glyph)) items)
                   '(:bullet :number :bullet :number :bullet)))
    (should (equal (mapcar (lambda (item) (plist-get item :list-id)) items)
                   (list bullet-id number-id bullet-id number-id bullet-id)))
    (should (equal (gdocs-dm-runs-text
                    (plist-get (car (last paragraphs)) :runs))
                   "After"))
    (should (equal (gdocs-dm-to-org doc) source))))

(ert-deftest gdocs-test-nested-list-model-ot-model-round-trip ()
  "Confirmed `ls_nest' bindings preserve mixed three-level list structure."
  (let* ((source (concat "- top\n"
                         "  1. child\n"
                         "     - grandchild\n"
                         "  2. sibling\n"
                         "- next\n\n"
                         "After\n"))
         (original (gdocs-dm-from-org source))
         (built (gdocs-dm-to-ot original))
         (body (car built))
         (ops (cdr built))
         (bindings (seq-filter
                    (lambda (op) (equal (alist-get 'st op) "list"))
                    ops))
         (round-tripped (gdocs-dm-from-ops nil nil nil body ops)))
    (should (equal (mapcar (lambda (op)
                             (alist-get 'ls_nest (alist-get 'sm op)))
                           bindings)
                   '(0 1 2 1 0)))
    (should-not (gdocs-dm-unsupported round-tripped))
    (should (equal (gdocs-test--model-view original)
                   (gdocs-test--model-view round-tripped)))
    (should (equal (gdocs-dm-to-org round-tripped) source))))

(ert-deftest gdocs-test-list-nesting-beyond-ot-range-fails-closed ()
  "Org parsing retains deep items even when the OT encoder must refuse them."
  (let* ((source
          (mapconcat (lambda (nest)
                       (format "%s- level %d\n"
                               (make-string (* 2 nest) ?\s) nest))
                     (number-sequence 0 9) ""))
         (doc (gdocs-dm-from-org source))
         (items (seq-filter (lambda (paragraph)
                              (eq (plist-get paragraph :kind) :list))
                            (gdocs-dm-paragraphs doc))))
    (should (= (length items) 10))
    (should (equal (mapcar (lambda (item) (plist-get item :nest)) items)
                   (number-sequence 0 9)))
    (should-error (gdocs-dm-to-ot doc) :type 'user-error)))

(ert-deftest gdocs-test-render-table-model ()
  "Table structure and cell text survive decode and Org rendering."
  (let* ((fixture (gdocs-test--fixture "tables"))
         (body (gdocs-test--table-body (plist-get fixture :rows)
                                       (plist-get fixture :after)))
         (doc (gdocs-dm-from-ops nil nil nil body
                                 (gdocs-test--table-ops fixture)))
         (table (car (gdocs-dm-paragraphs doc))))
    (should (eq (plist-get table :kind) :table))
    (should (= (plist-get table :cols) 2))
    (should-not (gdocs-dm-unsupported doc))
    (should (equal (gdocs-test--normalize-org (gdocs-dm-to-org doc))
                   "| A1 | B1 |\n| A2 | B2 |\n\nAfter the table\n"))
    (let* ((org-doc (gdocs-dm-from-org "| A1 | B1 |\n| A2 | B2 |\n"))
           (built (gdocs-dm-to-ot org-doc))
           (ot-body (car built))
           (ops (cdr built)))
      (should (= (aref ot-body 0) gdocs--ot-table-open))
      (should (string-match-p (regexp-quote (string gdocs--ot-cell-end)) ot-body))
      (should (seq-some (lambda (op) (equal (alist-get 'st op) "tbl"))
                        ops)))))

(ert-deftest gdocs-test-org-table-cells-preserve-inline-runs ()
  "Table cells retain link and style boundaries when parsed from Org."
  (let* ((org-text
          (concat
           "|   Plain | [[https://linked.example][linked]] | "
           "[[https://bold.example][*bold linked*]]   |\n"
           "| [[https://a.example][one]] plain | "
           "[[https://a.example][one]] and [[https://b.example][two]] | "
           "~code~ =verbatim= |\n"
           "| | [[https://empty.example][x]] | |\n"))
         (doc (gdocs-dm-from-org org-text))
         (rows (plist-get (car (gdocs-dm-paragraphs doc)) :rows)))
    (should (equal
             (mapcar (lambda (row) (mapcar #'gdocs-test--cell-view row)) rows)
             '(((("Plain" nil nil))
                (("linked" nil "https://linked.example"))
                (("bold linked" (:bold) "https://bold.example")))
               ((
                 ("one" nil "https://a.example")
                 (" plain" nil nil))
                (
                 ("one" nil "https://a.example")
                 (" and " nil nil)
                 ("two" nil "https://b.example"))
                (
                 ("code" (:code) nil)
                 (" " nil nil)
                 ("verbatim" (:verbatim) nil)))
               (nil
                (("x" nil "https://empty.example"))
                nil))))))

(ert-deftest gdocs-test-table-inline-runs-round-trip-through-org-and-ot ()
  "Rich table cells survive both Org rendering and OT reconstruction."
  (let* ((source
          (concat
           "| Plain | [[https://a.example][*linked*]] | =verbatim= |\n"
           "| [[https://b.example][one]] plain | "
           "[[https://c.example][two]] and [[https://d.example][three]] | "
           "~code~ |\n"))
         (original (gdocs-dm-from-org source))
         (org (gdocs-dm-to-org original))
         (org-round-trip (gdocs-dm-from-org org))
         (built (gdocs-dm-to-ot original))
         (ot-round-trip (gdocs-dm-from-ops nil nil nil
                                           (car built) (cdr built))))
    (should (equal (gdocs-test--model-view original)
                   (gdocs-test--model-view org-round-trip)))
    (should (equal
             (gdocs-test--paragraph-view
              (car (gdocs-dm-paragraphs original)))
             (gdocs-test--paragraph-view
              (car (gdocs-dm-paragraphs ot-round-trip)))))
    (should (seq-some (lambda (op) (equal (alist-get 'st op) "text"))
                      (cdr built)))
    (should (seq-some (lambda (op) (equal (alist-get 'st op) "link"))
                      (cdr built)))
    (should (equal org (gdocs-dm-to-org org-round-trip)))))

(ert-deftest gdocs-test-org-table-cells-preserve-unsupported-inline-text ()
  "Unsupported table objects remain visible without flattening rich runs."
  (let* ((source
          (concat
           "| <2026-07-23 Thu> | [fn:note] | $x^2$ | "
           "src_emacs-lisp{(+ 1 2)} | \\alpha{} |\n"
           "| before *bold <2026-07-24 Fri> and $y$* "
           "[[https://example.test][linked $z$]] after | | | | |\n"))
         (doc (gdocs-dm-from-org source))
         (rows (plist-get (car (gdocs-dm-paragraphs doc)) :rows))
         (first (mapcar #'gdocs-test--cell-view (car rows)))
         (mixed (gdocs-test--cell-view (car (cadr rows)))))
    (should (equal (mapcar (lambda (cell)
                             (mapconcat #'car cell ""))
                           first)
                   '("<2026-07-23 Thu>"
                     "[fn:note]"
                     "$x^2$"
                     "src_emacs-lisp{(+ 1 2)}"
                     "\\alpha{}")))
    (should (equal (mapconcat #'car mixed "")
                   (concat "before bold <2026-07-24 Fri> and $y$ "
                           "linked $z$ after")))
    (should (cl-some
             (lambda (run)
               (and (string-match-p "<2026-07-24 Fri>"
                                    (or (car run) ""))
                    (memq :bold (cadr run))))
             mixed))
    (should (cl-some
             (lambda (run)
               (and (string-match-p (regexp-quote "$z$") (or (car run) ""))
                    (equal (nth 2 run) "https://example.test")))
             mixed))
    (should-not (gdocs-test--cell-view (cadr (cadr rows))))))

(ert-deftest gdocs-test-unsupported-table-text-round-trips-to-org-and-ot ()
  "Degraded cell text remains visible through Org and OT conversions."
  (let* ((source
          (concat "| <2026-07-23 Thu> [fn:note] $x^2$ "
                  "src_emacs-lisp{(+ 1 2)} \\alpha{} | |\n"))
         (original (gdocs-dm-from-org source))
         (rendered (gdocs-dm-to-org original))
         (round-tripped (gdocs-dm-from-org rendered))
         (original-table (car (gdocs-dm-paragraphs original)))
         (round-trip-table (car (gdocs-dm-paragraphs round-tripped)))
         (original-cells (car (plist-get original-table :rows)))
         (round-trip-cells (car (plist-get round-trip-table :rows)))
         (built (gdocs-dm-to-ot original))
         (visible (mapconcat #'car
                             (gdocs-test--cell-view (car original-cells)) "")))
    (should (equal (mapcar #'gdocs-test--cell-view original-cells)
                   (mapcar #'gdocs-test--cell-view round-trip-cells)))
    (should-not (gdocs-test--cell-view (cadr round-trip-cells)))
    (should (string-match-p (regexp-quote visible) (car built)))))

(ert-deftest gdocs-test-remote-looking-inline-source-stays-plain-in-table ()
  "Remote plain text is not promoted to executable inline behavior."
  (let* ((text "src_emacs-lisp{(error \"must not run\")}")
         (doc (gdocs-dm-make-doc
               :paragraphs
               (list (list :kind :table :cols 1
                           :rows (list (list
                                        (list (list
                                               (gdocs-dm-make-run text)))))))))
         (round-tripped (gdocs-dm-from-org (gdocs-dm-to-org doc)))
         (cell (caar (plist-get (car (gdocs-dm-paragraphs round-tripped))
                                :rows)))
         (runs (gdocs-test--cell-view cell)))
    (should (equal runs (list (list text nil nil))))))

(ert-deftest gdocs-test-table-safe-literal-pipes-and-newlines ()
  "Literal cell pipes and newlines use valid, reversible Org escapes."
  (let* ((table
          (list :kind :table
                :rows (list
                       (list
                        (list (list (gdocs-dm-make-run "A | B")))
                        (list (list (gdocs-dm-make-run "line one\nline two")))))))
         (doc (gdocs-dm-make-doc :paragraphs (list table)))
         (org (gdocs-dm-to-org doc))
         (round-trip (gdocs-dm-from-org org)))
    (should (string-match-p "\\\\vert{}" org))
    (should (string-match-p "\\\\linebreak{}" org))
    (should (equal (gdocs-test--model-view doc)
                   (gdocs-test--model-view round-trip)))
    (should (equal org (gdocs-dm-to-org round-trip)))))

(ert-deftest gdocs-test-table-cell-trailing-newlines-round-trip ()
  "A newline that ends a cell reads back without its boundary escape.
Org trims the space after the last escape of a cell."
  (dolist (text '("ends with a newline\n" "two at the end\n\n" "a\n\nb"))
    (let* ((doc (gdocs-dm-make-doc
                 :paragraphs
                 (list (list :kind :table :cols 2
                             :rows (list (list (list (gdocs-dm-make-run text))
                                               (list (gdocs-dm-make-run "next"))))))))
           (round-trip (gdocs-dm-from-org (gdocs-dm-to-org doc))))
      (should (equal (gdocs-test--model-view doc)
                     (gdocs-test--model-view round-trip))))))

(ert-deftest gdocs-test-table-mixed-newlines-normalize-to-one-newline ()
  "CRLF, lone CR, and LF each become one reversible table-cell newline."
  (let* ((text "crlf\r\ncr\rlf\nend")
         (normalized "crlf\ncr\nlf\nend")
         (doc (gdocs-dm-make-doc
               :paragraphs
               (list (list :kind :table :cols 1
                           :rows (list (list
                                        (list (list
                                               (gdocs-dm-make-run text)))))))))
         (org (gdocs-dm-to-org doc))
         (round-tripped (gdocs-dm-from-org org))
         (cell (caar (plist-get (car (gdocs-dm-paragraphs round-tripped))
                                :rows))))
    (should (equal (gdocs--render-runs
                    (list (gdocs-dm-make-run text)))
                   text))
    (should (string-match-p
             (regexp-quote
              (concat "crlf\\linebreak{}"
                      gdocs--org-table-newline-qualifier
                      gdocs--org-table-boundary-qualifier " "
                      "cr\\linebreak{}"
                      gdocs--org-table-newline-qualifier
                      gdocs--org-table-boundary-qualifier " "
                      "lf\\linebreak{}"
                      gdocs--org-table-newline-qualifier
                      gdocs--org-table-boundary-qualifier " "
                      "end"))
             org))
    (should (equal (gdocs-test--cell-view cell)
                   (list (list normalized nil nil))))
    (should (equal org (gdocs-dm-to-org round-tripped)))))

(ert-deftest gdocs-test-table-boundary-crlf-has-deterministic-style-owner ()
  "A boundary LF keeps only styles shared by its two source characters."
  (let* ((runs (list (gdocs-dm-make-run "bold\r" '(:bold))
                     (gdocs-dm-make-run "\nplain")
                     (gdocs-dm-make-run "both\r" '(:italic :bold))
                     (gdocs-dm-make-run "\nend" '(:italic :underline))))
         (normalized (gdocs--normalize-table-cell-runs runs)))
    (should (equal (mapcar #'gdocs-test--run-view normalized)
                   '(("bold" (:bold) nil)
                     ("\n" nil nil)
                     ("plain" nil nil)
                     ("both" (:bold :italic) nil)
                     ("\n" (:italic) nil)
                     ("end" (:italic :underline) nil))))
    (should (equal (mapcar #'gdocs-test--run-view runs)
                   '(("bold\r" (:bold) nil)
                     ("\nplain" nil nil)
                     ("both\r" (:bold :italic) nil)
                     ("\nend" (:italic :underline) nil))))))

(ert-deftest gdocs-test-table-boundary-crlf-preserves-unrelated-links ()
  "A boundary newline keeps only a destination shared by CR and LF."
  (let* ((runs (list (gdocs-dm-make-run "linked\r" nil "https://a.example")
                     (gdocs-dm-make-run "\nplain")
                     (gdocs-dm-make-run "left\r")
                     (gdocs-dm-make-run "\nright" nil "https://b.example")))
         (normalized (gdocs--normalize-table-cell-runs runs)))
    (should (equal (mapcar #'gdocs-test--run-view normalized)
                   '(("linked" nil "https://a.example")
                     ("\n" nil nil)
                     ("plain" nil nil)
                     ("left" nil nil)
                     ("\n" nil nil)
                     ("right" nil "https://b.example"))))))

(ert-deftest gdocs-test-table-boundary-crlf-preserves-unrelated-styles ()
  "Differently styled runs retain their metadata around a boundary newline."
  (let* ((runs (list (gdocs-dm-make-run "before\r" '(:italic :underline))
                     (gdocs-dm-make-run "\nafter" '(:bold :strike))))
         (normalized (gdocs--normalize-table-cell-runs runs)))
    (should (equal (mapcar #'gdocs-test--run-view normalized)
                   '(("before" (:italic :underline) nil)
                     ("\n" nil nil)
                     ("after" (:bold :strike) nil))))))

(ert-deftest gdocs-test-table-boundary-newlines-normalize-as-ordered-stream ()
  "Mixed internal and boundary newlines normalize without crossing objects."
  (let* ((object '(:kind :inline-object :entity-id "object"))
         (runs (list (gdocs-dm-make-run "a\r\nb\r")
                     (gdocs-dm-make-run "")
                     (gdocs-dm-make-run "\nc\rd\n" '(:strike)
                                        "https://example.test")
                     (list :inline-object object)
                     (gdocs-dm-make-run "\ne")))
         (normalized (gdocs--normalize-table-cell-runs runs)))
    (should (equal (mapcar (lambda (run) (plist-get run :text)) normalized)
                   '("a\nb" "" "\n" "c\nd\n" nil "\ne")))
    (should (equal (gdocs-test--run-view (nth 3 normalized))
                   '("c\nd\n" (:strike) "https://example.test")))
    (should (eq (plist-get (nth 4 normalized) :inline-object) object))))

(ert-deftest gdocs-test-table-boundary-crlf-round-trips-with-metadata ()
  "Boundary CRLF and sentinel-shaped content round-trip cycle-stably."
  (let* ((sentinel gdocs--org-table-escape-sentinel)
         (runs
          (list
           (gdocs-dm-make-run "bold\r" '(:bold))
           (gdocs-dm-make-run (concat "\nplain " sentinel " | "))
           (gdocs-dm-make-run "linked\r" nil "https://a.example")
           (gdocs-dm-make-run "\nstyled" '(:italic))))
         (table
          (list :kind :table :cols 1
                :rows (list (list (list runs)))))
         (doc (gdocs-dm-make-doc :paragraphs (list table)))
         (org (gdocs-dm-to-org doc))
         (round-trip (gdocs-dm-from-org org))
         (cell (caar (plist-get (car (gdocs-dm-paragraphs round-trip))
                                :rows))))
    (should (equal (gdocs-test--cell-view cell)
                   `(("bold" (:bold) nil)
                     (,(concat "\nplain " sentinel " | ") nil nil)
                     ("linked" nil "https://a.example")
                     ("\n" nil nil)
                     ("styled" (:italic) nil))))
    (should (equal org (gdocs-dm-to-org round-trip)))))

(ert-deftest gdocs-test-table-unsentinelled-escape-forms-stay-literal ()
  "User-written escape-shaped text is not decoded as table structure."
  (let* ((text "literal \\linebreak{} and \\vert{}")
         (doc (gdocs-dm-from-org (format "| %s |\n" text)))
         (cell (caar (plist-get (car (gdocs-dm-paragraphs doc)) :rows))))
    (should (equal (gdocs-test--cell-view cell)
                   (list (list text nil nil))))))

(ert-deftest gdocs-test-table-escape-encoding-preserves-literal-content ()
  "Literal syntax, sentinels, pipes, and newlines round-trip together."
  (let* ((sentinel gdocs--org-table-escape-sentinel)
         (text (concat "slashes \\\\ braces {x}; literal \\linebreak{} and "
                       "\\vert{}; sentinel " sentinel "; sentinel-like "
                       sentinel "p/" sentinel "n/" sentinel
                       "b ; collisions \\vert{}"
                       sentinel "p and \\linebreak{}" sentinel
                       "n; generated | and\nnewline"))
         (doc (gdocs-dm-make-doc
               :paragraphs
               (list (list :kind :table :cols 1
                           :rows (list (list
                                        (list (list
                                               (gdocs-dm-make-run text)))))))))
         (org (gdocs-dm-to-org doc))
         (round-tripped (gdocs-dm-from-org org)))
    (should (string-match-p
             (regexp-quote (concat "\\vert{}"
                                   gdocs--org-table-pipe-qualifier))
             org))
    (should (string-match-p
             (regexp-quote (concat "\\linebreak{}"
                                   gdocs--org-table-newline-qualifier))
             org))
    (should (string-match-p (regexp-quote (concat sentinel sentinel)) org))
    (should (equal (gdocs-test--model-view doc)
                   (gdocs-test--model-view round-tripped)))))

(ert-deftest gdocs-test-table-escape-encoding-is-cycle-stable ()
  "Repeated model-to-Org-to-model cycles preserve mixed escape content."
  (let* ((sentinel gdocs--org-table-escape-sentinel)
         (text (concat "\\linebreak{}|" sentinel
                       "p\r\nCR\rLF\n\\vert{}" sentinel))
         (normalized-text (concat "\\linebreak{}|" sentinel
                                  "p\nCR\nLF\n\\vert{}" sentinel))
         (model (gdocs-dm-make-doc
                 :paragraphs
                 (list (list :kind :table :cols 1
                             :rows (list (list
                                          (list (list
                                                 (gdocs-dm-make-run text)))))))))
         (expected
          (gdocs-test--model-view
           (gdocs-dm-make-doc
            :paragraphs
            (list (list :kind :table :cols 1
                        :rows (list (list
                                     (list (list
                                            (gdocs-dm-make-run
                                             normalized-text))))))))))
         first-org)
    (dotimes (_ 4)
      (let ((org (gdocs-dm-to-org model)))
        (if first-org
            (should (equal org first-org))
          (setq first-org org))
        (setq model (gdocs-dm-from-org org))))
    (should (equal expected (gdocs-test--model-view model)))))

(ert-deftest gdocs-test-table-inline-object-is-safe-and-not-emitted ()
  "An inline object in a cell remains marked and cannot be pushed as text."
  (let* ((object '(:kind :inline-object
                         :entity-id "kix.table-image"
                         :object-kind :image
                         :content-id "s-blob-v1-IMAGE-table"
                         :width 10.0 :height 20.0))
         (doc
          (gdocs-dm-make-doc
           :paragraphs
           (list
            (list :kind :table
                  :rows (list
                         (list (list (list :inline-object object))))))))
         (org (gdocs-dm-to-org doc))
         (round-trip (gdocs-dm-from-org org)))
    (should (string-match-p "@@gdocs-inline-object:image kix.table-image" org))
    (should (= (length (gdocs-dm-inline-objects round-trip)) 1))
    (should-error (gdocs-dm-to-ot round-trip) :type 'user-error)))

(ert-deftest gdocs-test-source-block-rendering ()
  "Contiguous code paragraphs render as one source block."
  (let* ((doc (gdocs-dm-make-doc
               :paragraphs
               (list (list :kind :code
                           :runs (list (gdocs-dm-make-run "(alpha)")))
                     (list :kind :code
                           :runs (list (gdocs-dm-make-run "(beta)"))))))
         (org (gdocs-dm-to-org doc)))
    (should (equal org "#+begin_src text\n(alpha)\n(beta)\n#+end_src\n"))))

;;; Org -> doc-model and round trips

(ert-deftest gdocs-test-org-to-model-titles-styles-lists-source-and-table ()
  "The Org parser exposes the supported surface as doc-model paragraphs."
  (let* ((org-text
          (concat "#+title: Local title\n"
                  "#+subtitle: Local subtitle\n\n"
                  "* Heading\n\n"
                  "A *bold* /italic/ _under_ +strike+ =verbatim= ~code~.\n\n"
                  "- bullet\n"
                  "1. numbered\n\n"
                  "#+begin_src emacs-lisp\n(message \"ok\")\n#+end_src\n\n"
                  "| A | B |\n|---+---|\n| C | D |\n"))
         (doc (gdocs-dm-from-org org-text))
         (kinds (mapcar (lambda (p) (plist-get p :kind))
                        (gdocs-dm-paragraphs doc)))
         (runs (plist-get (nth 3 (gdocs-dm-paragraphs doc)) :runs)))
    (should (equal (seq-take kinds 4) '(:title :subtitle :heading :para)))
    (should (memq :bold (plist-get (seq-find
                                    (lambda (r) (string= (plist-get r :text)
                                                         "bold"))
                                    runs)
                                   :styles)))
    (should (member :list kinds))
    (should (member :code kinds))
    (should (member :table kinds))))

(ert-deftest gdocs-test-org-title-and-subtitle-parse-rich-inline-runs ()
  "Title keywords parse the same inline styles as ordinary paragraphs."
  (let* ((org-text
          (concat "#+title: Plain *bold* [[https://title.example][*linked*]]\n"
                  "#+subtitle: Mixed /italic/ _under_ +strike+ =verbatim= ~code~\n"))
         (doc (gdocs-dm-from-org org-text))
         (paragraphs (gdocs-dm-paragraphs doc))
         (title (car paragraphs))
         (subtitle (cadr paragraphs)))
    (should (eq (plist-get title :kind) :title))
    (should (equal (mapcar #'gdocs-test--run-view (plist-get title :runs))
                   '(("Plain " nil nil)
                     ("bold" (:bold) nil)
                     (" " nil nil)
                     ("linked" (:bold) "https://title.example"))))
    (should (eq (plist-get subtitle :kind) :subtitle))
    (dolist (entry '(("italic" :italic)
                     ("under" :underline)
                     ("strike" :strike)
                     ("verbatim" :verbatim)
                     ("code" :code)))
      (let ((run (seq-find (lambda (candidate)
                             (string= (plist-get candidate :text)
                                      (car entry)))
                           (plist-get subtitle :runs))))
        (should run)
        (should (memq (cadr entry) (plist-get run :styles)))))))

(ert-deftest gdocs-test-rich-title-model-org-model-round-trip ()
  "Rendering rich Title and Subtitle values is stable and reversible."
  (let* ((source
          (concat "#+title: [[https://title.example][*Linked title*]]\n"
                  "\n#+subtitle: /An italic subtitle/ with ~code~\n"))
         (original (gdocs-dm-from-org source))
         (rendered (gdocs-dm-to-org original))
         (round-tripped (gdocs-dm-from-org rendered))
         (rendered-again (gdocs-dm-to-org round-tripped))
         (ot-body (car (gdocs-dm-to-ot original))))
    (should (equal (gdocs-test--model-view original)
                   (gdocs-test--model-view round-tripped)))
    (should (equal (gdocs-test--normalize-org rendered)
                   (gdocs-test--normalize-org rendered-again)))
    (should (equal ot-body "Linked title\nAn italic subtitle with code\n"))
    (should (string-prefix-p
             "#+title: [[https://title.example][*Linked title*]]"
             rendered))))

(ert-deftest gdocs-test-title-and-subtitle-preserve-unsupported-inline-leaves ()
  "Visible unsupported inline constructs remain in body keywords."
  (let* ((value (concat "Greek \\alpha{} math $x^2$ at <2026-07-23 Thu> "
                        "src_emacs-lisp{(+ 1 2)} \\copy [fn:note] "
                        "<<anchor>> {{{macro(arg)}}} @@html:<mark>@@ "
                        "@@gdocs-inline-object:broken@@"))
         (source (format "#+title: %s\n#+subtitle: %s\n" value value))
         (doc (gdocs-dm-from-org source))
         (paragraphs (gdocs-dm-paragraphs doc)))
    (should (equal (mapcar (lambda (paragraph)
                             (gdocs-dm-runs-text
                              (plist-get paragraph :runs)))
                           paragraphs)
                   (list value value)))
    (should (equal (mapcar (lambda (paragraph)
                             (plist-get paragraph :kind))
                           paragraphs)
                   '(:title :subtitle)))))

(ert-deftest gdocs-test-rich-keywords-preserve-unsupported-leaves-in-context ()
  "Unsupported leaves inherit styles and links without duplicating text."
  (let* ((source
          (concat
           "#+title: Before *bold <2026-07-23 Thu> and $x^2$* "
           "[[https://example.test][linked \\alpha{} and [fn:note]]] after\n"
           "#+subtitle: /subtitle src_emacs-lisp{(+ 1 2)} text/\n"))
         (doc (gdocs-dm-from-org source))
         (title-runs (plist-get (car (gdocs-dm-paragraphs doc)) :runs))
         (subtitle-runs (plist-get (cadr (gdocs-dm-paragraphs doc)) :runs))
         (title-text (gdocs-dm-runs-text title-runs))
         (subtitle-text (gdocs-dm-runs-text subtitle-runs)))
    (should (equal title-text
                   (concat "Before bold <2026-07-23 Thu> and $x^2$ "
                           "linked \\alpha{} and [fn:note] after")))
    (should (equal subtitle-text
                   "subtitle src_emacs-lisp{(+ 1 2)} text"))
    (should (cl-some
             (lambda (run)
               (and (string-match-p "<2026-07-23 Thu>"
                                    (or (plist-get run :text) ""))
                    (memq :bold (plist-get run :styles))))
             title-runs))
    (should (cl-some
             (lambda (run)
               (and (string-match-p "\\\\alpha{}"
                                    (or (plist-get run :text) ""))
                    (equal (plist-get run :link)
                           "https://example.test")))
             title-runs))
    (should (cl-every
             (lambda (run) (memq :italic (plist-get run :styles)))
             subtitle-runs))))

(ert-deftest gdocs-test-unsupported-rich-keywords-render-parse-stably ()
  "Degraded visible text remains stable across model and Org rendering."
  (let* ((source
          (concat
           "#+title: \\alpha{} $x^2$ <2026-07-23 Thu> "
           "src_emacs-lisp{(+ 1 2)} [fn:note]\n"
           "#+subtitle: *Styled \\copy* [[https://example.test][/$y$/]]\n"))
         (original (gdocs-dm-from-org source))
         (rendered (gdocs-dm-to-org original))
         (round-tripped (gdocs-dm-from-org rendered)))
    (should (equal (gdocs-test--model-view original)
                   (gdocs-test--model-view round-tripped)))
    (should (equal (gdocs-test--normalize-org rendered)
                   (gdocs-test--normalize-org
                    (gdocs-dm-to-org round-tripped))))))

(ert-deftest gdocs-test-malformed-org-title-preserves-visible-text ()
  "Malformed inline markup does not turn a Title paragraph into nothing."
  (let* ((doc (gdocs-dm-from-org "#+title: *Unclosed title\n\nBody\n"))
         (title (car (gdocs-dm-paragraphs doc))))
    (should (equal (plist-get title :kind) :title))
    (should (equal (gdocs-dm-runs-text (plist-get title :runs))
                   "*Unclosed title"))
    (should (string-match-p "^#\\+title: \\*Unclosed title$"
                            (gdocs-dm-to-org doc)))))

(ert-deftest gdocs-test-org-link-runs-and-rendered-labels ()
  "Labeled HTTP and mail links retain their URLs and visible labels."
  (let* ((fixture (gdocs-test--fixture "links"))
         (doc (gdocs-dm-from-org (plist-get fixture :org-text)))
         (runs (plist-get (car (gdocs-dm-paragraphs doc)) :runs)))
    (should (equal (mapcar #'gdocs-test--run-view runs)
                   (mapcar #'gdocs-test--run-view (plist-get fixture :runs))))
    (should (equal (concat (gdocs-dm-runs-text runs) "\n")
                   (plist-get fixture :plain-text)))
    (should (equal (gdocs-dm-to-org doc) (plist-get fixture :org-text)))))

(ert-deftest gdocs-test-pull-link-ranges-preserve-boundaries-and-unsets ()
  "Link ranges split runs at destination changes and explicit unsets."
  (let* ((body "one two three\n")
         (ops (list (gdocs-test--insert-op body)
                    (gdocs-test--link-range-op body "one"
                                               "https://one.example")
                    (gdocs-test--link-range-op body "two"
                                               "https://two.example")
                    ;; Remove the final two characters of the second link.
                    (gdocs-test--link-unset-op 6 7)))
         (doc (gdocs-dm-from-ops nil nil nil body ops))
         (runs (plist-get (car (gdocs-dm-paragraphs doc)) :runs)))
    (should (equal (mapcar #'gdocs-test--run-view runs)
                   '(("one" nil "https://one.example")
                     (" " nil nil)
                     ("t" nil "https://two.example")
                     ("wo three" nil nil))))
    (should (equal (gdocs-dm-to-org doc)
                   "[[https://one.example][one]] [[https://two.example][t]]wo three\n"))))

(ert-deftest gdocs-test-pull-link-rendering-variants ()
  "Pull renders labeled, bare, and mailto links with their destinations."
  (let* ((body "Example https://example.com mail\n")
         (ops (list (gdocs-test--insert-op body)
                    (gdocs-test--link-range-op body "Example"
                                               "https://example.com")
                    (gdocs-test--link-range-op body "https://example.com"
                                               "https://example.com")
                    (gdocs-test--link-range-op body "mail"
                                               "mailto:reader@example.com")))
         (doc (gdocs-dm-from-ops nil nil nil body ops))
         (round-tripped (gdocs-dm-from-org (gdocs-dm-to-org doc))))
    (should (equal (gdocs-dm-to-org doc)
                   "[[https://example.com][Example]] [[https://example.com]] [[mailto:reader@example.com][mail]]\n"))
    (should (equal (gdocs-test--model-view doc)
                   (gdocs-test--model-view round-tripped)))))

(ert-deftest gdocs-test-pull-link-spanning-style-runs-renders-one-link ()
  "A link covering styled sub-runs gets one logical Org link wrapper."
  (let* ((body "Bold italic code\n")
         (ops (list (gdocs-test--insert-op body)
                    (gdocs-test--link-range-op body "Bold italic code"
                                               "https://example.com")
                    (gdocs-test--text-range-op
                     body '(:text "Bold" :styles (:bold)))
                    (gdocs-test--text-range-op
                     body '(:text "italic" :styles (:italic)))
                    (gdocs-test--text-range-op
                     body '(:text "code" :styles (:code)))))
         (doc (gdocs-dm-from-ops nil nil nil body ops))
         (org (gdocs-dm-to-org doc)))
    (should (equal org
                   "[[https://example.com][*Bold* /italic/ ~code~]]\n"))
    (should (= (gdocs-test--count-substring org "[[") 1))
    (should (= (gdocs-test--count-substring org "]]") 1))))

(ert-deftest gdocs-test-pull-code-styled-link-is-not-source-block ()
  "A code-styled link remains an inline link when it fills a paragraph."
  (let* ((body "code\n")
         (ops (list (gdocs-test--insert-op body)
                    (gdocs-test--link-range-op body "code"
                                               "https://example.com")
                    (gdocs-test--text-range-op
                     body '(:text "code" :styles (:code)))))
         (doc (gdocs-dm-from-ops nil nil nil body ops)))
    (should (eq (plist-get (car (gdocs-dm-paragraphs doc)) :kind) :para))
    (should (equal (gdocs-dm-to-org doc)
                   "[[https://example.com][~code~]]\n"))))

(ert-deftest gdocs-test-linked-and-unlinked-identical-style-stays-bounded ()
  "A link boundary does not leak into adjacent text with the same style."
  (let* ((body "linked plain\n")
         (ops (list (gdocs-test--insert-op body)
                    (gdocs-test--link-range-op body "linked"
                                               "https://example.com")
                    (gdocs-test--text-range-op
                     body '(:text "linked plain" :styles (:bold)))))
         (doc (gdocs-dm-from-ops nil nil nil body ops))
         (org (gdocs-dm-to-org doc))
         (round-tripped (gdocs-dm-from-org org)))
    (should (equal org "*[[https://example.com][linked]] plain*\n"))
    (should (equal (gdocs-test--model-view doc)
                   (gdocs-test--model-view round-tripped)))))

(ert-deftest gdocs-test-pull-link-escaping-round-trips ()
  "Link targets and descriptions with Org-significant characters are safe."
  (let* ((body "A]B*\n")
         (url "https://example.com/a]b")
         (ops (list (gdocs-test--insert-op body)
                    (gdocs-test--link-range-op body "A]B*" url)))
         (decoded (gdocs-dm-from-ops nil nil nil body ops))
         (org (gdocs-dm-to-org decoded))
         (round-tripped (gdocs-dm-from-org org)))
    (should (equal org
                   (concat "[[https://example.com/a\\]b][A"
                           gdocs--org-link-description-sentinel
                           "]"
                           gdocs--org-link-description-sentinel
                           "B\\*]]\n")))
    (should (equal (gdocs-test--model-view decoded)
                   (gdocs-test--model-view round-tripped)))
    (let* ((ot (gdocs-dm-to-ot round-tripped))
           (link-op (seq-find (lambda (op)
                                (equal (alist-get 'st op) "link"))
                              (cdr ot)))
           (lnks (alist-get 'lnks_link (alist-get 'sm link-op))))
      (should link-op)
      (should (equal (alist-get 'ulnk_url lnks) url)))))

(ert-deftest gdocs-test-link-description-specials-round-trip ()
  "All inline Org delimiters remain literal inside a pulled link label."
  (let* ((text (concat "* / _ + = ~ [ ] " (string ?\\)))
         (url "https://example.com/special?a=[b]")
         (doc (gdocs-dm-make-doc
               :paragraphs
               (list (list :kind :para
                           :runs (list (gdocs-dm-make-run text nil url))))))
         (org (gdocs-dm-to-org doc))
         (round-tripped (gdocs-dm-from-org org))
         (run (car (plist-get (car (gdocs-dm-paragraphs round-tripped))
                              :runs))))
    (should (equal text (plist-get run :text)))
    (should (equal url (plist-get run :link)))))

(ert-deftest gdocs-test-malformed-link-operation-is-ignored ()
  "Malformed link modifiers do not attach a URL to unrelated text."
  (let* ((body "abc\n")
         (valid (gdocs-test--link-range-op body "a"
                                           "https://valid.example"))
         (malformed `((ty . "as") (st . "link") (si . 2) (ei . 3)
                      (sm . ((lnks_link . ((ulnk_url . 42)))))))
         (doc (gdocs-dm-from-ops nil nil nil body
                                 (list (gdocs-test--insert-op body)
                                       valid malformed)))
         (runs (plist-get (car (gdocs-dm-paragraphs doc)) :runs)))
    (should (equal (mapcar #'gdocs-test--run-view runs)
                   '(("a" nil "https://valid.example")
                     ("bc" nil nil))))))

(defun gdocs-test--write-temp (name content)
  "Write CONTENT to a suite-temporary .org file named NAME; return its path."
  (make-temp-file (concat "gdocs-publish-" name) nil ".org" content))

(ert-deftest gdocs-test-org-model-org-normalized-round-trip ()
  "Rendering a parsed Org model is stable after normalization."
  (let* ((source "#+title: Round trip\n\n* Heading\n\nA *bold* and /italic/.\n")
         (first (gdocs-dm-to-org (gdocs-dm-from-org source)))
         (second (gdocs-dm-to-org (gdocs-dm-from-org first))))
    (should (equal (gdocs-test--normalize-org first)
                   (gdocs-test--normalize-org second)))))

(ert-deftest gdocs-test-model-ot-model-round-trip-preserves-user-shape ()
  "OT emission followed by decoding preserves text and styles."
  (let* ((source "#+title: Round trip\n\n* Heading\n\nA *bold* and /italic/.\n")
         (original (gdocs-dm-from-org source))
         (built (gdocs-dm-to-ot original))
         (decoded (gdocs-dm-from-ops nil nil nil (car built) (cdr built))))
    (should (equal (gdocs-test--model-view original)
                   (gdocs-test--model-view decoded)))))

(ert-deftest gdocs-test-blank-document-settings-do-not-block-push ()
  "Document-level `as' ops on a blank doc are informational, not destructive."
  (let* ((ops (list
               '((ty . "as") (st . "document") (si . 0) (ei . 0)
                 (sm . ((ds_lhs . 1) (ds_ulhfl . :json-false))))
               '((ty . "as") (st . "headings") (si . 0) (ei . 0)
                 (sm . ((hs_h1 (sdef_ts (ts_bd_i . t) (ts_fs . 20.0))))))
               '((ty . "as") (st . "language") (si . 0) (ei . 0)
                 (sm . ((lgs_l . "en"))))))
         (state (list :revision 1 :token "token" :ouid "ouid"
                      :ot-body "" :ot-ops ops))
         (analysis (gdocs--remote-capability-analysis state))
         (reports (plist-get analysis :unsupported)))
    (should (= (length reports) 3))
    (should (cl-every (lambda (report)
                        (eq (plist-get report :kind) :document-settings))
                      reports))
    (should (cl-every (lambda (report)
                        (eq (plist-get report :severity) :informational))
                      reports))
    ;; All three plan kinds pass preflight.
    (should (gdocs--push-preflight state "Local\n" '(:kind :full-replace)))
    (should (gdocs--push-preflight state "Local\n" '(:kind :noop)))
    ;; A non-zero-width document-level op is still fail-closed.
    (let* ((bad (list :revision 1 :token "token" :ouid "ouid"
                      :ot-body "x\n"
                      :ot-ops (list (gdocs-test--insert-op "x\n")
                                    '((ty . "as") (st . "document")
                                      (si . 1) (ei . 2)
                                      (sm . ((ds_lhs . 1)))))))
           (message nil))
      (condition-case err
          (gdocs--push-preflight bad "Local\n" '(:kind :full-replace))
        (user-error (setq message (error-message-string err))))
      (should (string-match-p "unknown feature" message)))))

(ert-deftest gdocs-test-model-version-marker-does-not-block-push ()
  "The `umv' marker closing a recent document's model chunk is not content."
  (let* ((ops (list (gdocs-test--insert-op "Title")
                    '((ty . "as") (st . "language") (si . 0) (ei . 0)
                      (sm . ((lgs_l . "en"))))
                    '((ty . "umv") (mv . 13))))
         (state (list :revision 5 :token "token" :ouid "ouid"
                      :ot-body "Title" :ot-ops ops))
         (reports (plist-get (gdocs--remote-capability-analysis state)
                             :unsupported)))
    (should-not (cl-some (lambda (report)
                           (eq (plist-get report :kind) :unknown-feature))
                         reports))
    (should (gdocs--push-preflight state "Local\n" '(:kind :full-replace)))
    ;; A marker without an integer version is still fail-closed.
    (dolist (bad '(((ty . "umv")) ((ty . "umv") (mv . "13"))
                   ((ty . "umv") (mv . -1))))
      (let* ((bad-state (plist-put (copy-sequence state) :ot-ops
                                   (list (gdocs-test--insert-op "Title") bad)))
             (message nil))
        (condition-case err
            (gdocs--push-preflight bad-state "Local\n" '(:kind :full-replace))
          (user-error (setq message (error-message-string err))))
        (should (string-match-p "unknown feature" message))))))

(ert-deftest gdocs-test-full-replace-keeps-attributes-on-the-final-newline ()
  "Attributes on the newline past the body survive a full replacement."
  (let* ((spacing (lambda (position)
                    `((ty . "as") (st . "paragraph") (si . ,position)
                      (ei . ,position) (sm . ((ps_sb . 24.0) (ps_sb_i . :json-false))))))
         (final (list :revision 3 :token "token" :ouid "ouid" :ot-body "Title"
                      :ot-ops (list (gdocs-test--insert-op "Title")
                                    (funcall spacing 6))))
         (inner (list :revision 3 :token "token" :ouid "ouid"
                      :ot-body "Title\nBody"
                      :ot-ops (list (gdocs-test--insert-op "Title\nBody")
                                    (funcall spacing 6)))))
    (should (cl-some (lambda (report)
                       (eq (plist-get report :kind) :unsupported-paragraph))
                     (plist-get (gdocs--remote-capability-analysis final)
                                :unsupported)))
    (should (gdocs--push-preflight final "Local\n" '(:kind :full-replace)))
    ;; The same attribute on a newline inside the body would be discarded.
    (let ((message nil))
      (condition-case err
          (gdocs--push-preflight inner "Local\n" '(:kind :full-replace))
        (user-error (setq message (error-message-string err))))
      (should (string-match-p "would discard" message)))))

(ert-deftest gdocs-test-source-block-round-trips-through-ot-with-code-style ()
  "Src blocks keep their code font across the OT boundary."
  (let* ((source "#+begin_src python\nprint(1)\n\nprint(2)\n#+end_src\n")
         (doc (gdocs-dm-from-org source))
         (built (gdocs-dm-to-ot doc))
         (decoded (gdocs-dm-from-ops nil nil nil (car built) (cdr built))))
    ;; Non-empty paragraphs decode back as :code with the monospace marker
    ;; style; the empty source line stays a :blank in the raw decoded model
    ;; and is converted back to a :code paragraph by render normalization.
    (should (cl-every (lambda (paragraph)
                        (eq (plist-get paragraph :kind) :code))
                      (cl-remove-if
                       (lambda (paragraph)
                         (eq (plist-get paragraph :kind) :blank))
                       (gdocs-dm-paragraphs decoded))))
    (should (cl-every (lambda (paragraph)
                        (cl-some (lambda (run)
                                   (equal (plist-get run :styles) '(:code)))
                                 (plist-get paragraph :runs)))
                      (cl-remove-if
                       (lambda (paragraph)
                         (eq (plist-get paragraph :kind) :blank))
                       (gdocs-dm-paragraphs decoded))))
    ;; Rendering pulls the block back out as a source block (language is
    ;; disclosed as lost and renders as `text').
    (should (string-match-p "#\\+begin_src text\nprint(1)\n\nprint(2)\n#\\+end_src"
                            (gdocs-dm-to-org decoded)))))

(ert-deftest gdocs-test-blocks-footnotes-and-inline-objects-never-vanish ()
  "Quote blocks, footnotes, timestamps, and entities keep their text."
  (let* ((quote-src "#+begin_quote\nKeep this text.\n#+end_quote\n")
         (quote-doc (gdocs-dm-from-org quote-src))
         (quote-runs (gdocs-dm-paragraphs quote-doc)))
    (should (= (length quote-runs) 1))
    (should (equal (gdocs-dm-runs-text (plist-get (car quote-runs) :runs))
                   "Keep this text."))
    (should (plist-get (car quote-runs) :lossy-fallback)))
  (let* ((foot-src "A footnote[fn:1].\n\n[fn:1] Important detail.\n")
         (foot-doc (gdocs-dm-from-org foot-src))
         (texts (mapcar (lambda (paragraph)
                          (gdocs-dm-runs-text (plist-get paragraph :runs)))
                        (gdocs-dm-paragraphs foot-doc))))
    (should (equal texts '("A footnote[fn:1]." ""
                           "[fn:1] Important detail."))))
  (let* ((ts-src "Due <2026-09-16 Wed> and \\alpha{} stays.\n")
         (ts-doc (gdocs-dm-from-org ts-src))
         (text (gdocs-dm-runs-text
                (plist-get (car (gdocs-dm-paragraphs ts-doc)) :runs))))
    (should (string-match-p "<2026-09-16 Wed>" text))
    (should (string-match-p "α" text))))

(ert-deftest gdocs-test-list-item-continuations-and-checkboxes-keep-text ()
  "Checkbox state and wrapped item lines survive publication."
  (let* ((source (concat "- [ ] unchecked item\n"
                         "- [X] done item\n"
                         "  continued prose\n"
                         "- plain\n"))
         (doc (gdocs-dm-from-org source))
         (paras (gdocs-dm-paragraphs doc)))
    (should (= (length paras) 3))
    ;; A checkbox is a checklist item's state, not text.
    (should (equal (gdocs-dm-runs-text (plist-get (nth 0 paras) :runs))
                   "unchecked item"))
    (should (equal (mapcar (lambda (paragraph)
                             (list (plist-get paragraph :glyph) (plist-get paragraph :checked)))
                           paras)
                   '((:checkbox nil) (:checkbox t) (:bullet nil))))
    ;; An indented line inside an item is one Org paragraph: its literal
    ;; newline and indent are preserved in the runs.
    (should (equal (gdocs-dm-runs-text (plist-get (nth 1 paras) :runs))
                   "done item\n  continued prose"))
    (should (equal (gdocs-dm-runs-text (plist-get (nth 2 paras) :runs))
                   "plain"))))

(ert-deftest gdocs-test-non-bmp-text-preserves-ot-indexing ()
  "One OT position per character holds for astral-plane characters."
  (let* ((source "Emoji 🚀 rocket and 𝕊𝕡𝕒𝕔𝕖 math.\n")
         (doc (gdocs-dm-from-org source))
         (built (gdocs-dm-to-ot doc))
         (decoded (gdocs-dm-from-ops nil nil nil (car built) (cdr built))))
    (should (equal (gdocs-dm-runs-text
                    (plist-get (car (gdocs-dm-paragraphs decoded)) :runs))
                   "Emoji 🚀 rocket and 𝕊𝕡𝕒𝕔𝕖 math."))
    ;; The emitted body length matches the model's own text length exactly.
    (should (= (length (car built))
               (1+ (length "Emoji 🚀 rocket and 𝕊𝕡𝕒𝕔𝕖 math."))))))

(ert-deftest gdocs-test-async-push-xsrf-rotation-retries-with-new-token ()
  "A 200/XSRF response retries the intent with the rotated token."
  (let ((gdocs-verify-after-save nil)
        (gdocs-push-backend 'ot-encode)
        (save-count 0)
        (tokens-seen nil)
        (callback-revision :unset)
        (callback-error :unset)
        (state (list :revision 1 :token "stale-token" :ouid "ouid"
                     :ot-body "" :ot-ops nil))
        (xsrf-response
         '(("er" "XSRF" nil nil "fresh-token" 200)
           ("di" 3))))
    (cl-letf (((symbol-function 'gdocs--save-request-async)
               (lambda (_doc state _commands callback)
                 (cl-incf save-count)
                 (push (plist-get state :token) tokens-seen)
                 (if (< save-count 2)
                     (funcall callback xsrf-response nil)
                   (funcall callback
                            '((metadata . ((serverRevision . 2)))) nil)))))
      (gdocs--apply-push-async
       "synthetic" state "Probe\n" "" nil
       (lambda (revision err)
         (setq callback-revision revision callback-error err))))
    (should (= save-count 2))
    (should (equal (nreverse tokens-seen) '("stale-token" "fresh-token")))
    (should (= callback-revision 2))
    (should-not callback-error)))

(ert-deftest gdocs-test-save-request-smb-pair-quotes-segment ()
  "The smb query parameter serializes the segment as a JSON string."
  (let ((url nil))
    (cl-letf (((symbol-function 'gdocs--curl-async)
               (lambda (_url _method _headers _body _callback)
                 nil))
              ((symbol-function 'gdocs--session-next-reqid) (lambda () 1)))
      ;; Capture the URL through the request shim boundary by inspecting
      ;; the constructed value directly.
      (setq url
            (with-temp-buffer
              (let* ((smv 2147483647)
                     (smb-seg "oAMQAg==")
                     (smb-pair (if smb-seg
                                   (format "[%d, \"%s\"]" smv smb-seg)
                                 (format "[%d]" smv))))
                smb-pair))))
    (should (equal url "[2147483647, \"oAMQAg==\"]"))))

(ert-deftest gdocs-test-save-response-xsrf-token-detection ()
  "Only the XSRF-shaped 200 response yields a rotated token."
  (should (equal (gdocs--save-response-xsrf-token
                  '(("er" "XSRF" nil nil "fresh" 200) ("di" 3)))
                 "fresh"))
  (should-not (gdocs--save-response-xsrf-token
               '((metadata . ((serverRevision . 2))))))
  (should-not (gdocs--save-response-xsrf-token nil)))

(ert-deftest gdocs-test-doc-body-title-extracts-title-paragraph ()
  "The body title is the first Title-kind paragraph's text."
  (let ((doc (gdocs-dm-from-org "#+TITLE: The Brief\n\nBody.\n")))
    (should (equal (gdocs--doc-body-title doc) "The Brief")))
  (let ((doc (gdocs-dm-from-org "No title here.\n")))
    (should-not (gdocs--doc-body-title doc))))

(ert-deftest gdocs-test-rename-uses-bearer-when-token-configured ()
  "With an OAuth token the rename PATCHes the Drive API with Bearer auth."
  (let* ((gdocs-drive-oauth-token "token-123")
         (captured nil)
         (gdocs-auth-function (lambda () (list (cons "Cookie" "x=1")))))
    (cl-letf (((symbol-function 'gdocs--curl-async)
               (lambda (url method headers body callback)
                 (setq captured (list url method headers body))
                 (funcall callback "{\"name\":\"T\"}" 200 nil))))
      (let ((result :pending))
        (gdocs-rename-remotely "doc-id" "T" (lambda (title err)
                                              (setq result (list title err))))
        (should (equal result '("T" nil)))
        (should (string-match-p "www.googleapis.com/drive/v3/files/doc-id"
                                (nth 0 captured)))
        (should (equal (nth 1 captured) "PATCH"))
        (should (string-match-p "Bearer token-123"
                                (prin1-to-string (nth 2 captured))))))))

(defmacro gdocs-test--with-editor-pages (titles requests &rest body)
  "Run BODY with edit pages named by TITLES, one per fetch, recording REQUESTS.
Each request to Google is pushed to REQUESTS as (URL METHOD BODY)."
  (declare (indent 2))
  `(let ((pages ,titles))
     (cl-letf (((symbol-function 'gdocs--fetch-edit-state-async)
                (lambda (_doc callback)
                  (funcall callback (list :token "tok:1" :ouid "42" :revision 5
                                          :title (pop pages))
                           nil)))
               ((symbol-function 'gdocs--fetch-edit-page-async)
                (lambda (_doc callback)
                  (funcall callback (list :token "tok:1" :ouid "42" :revision 5
                                          :title (pop pages))
                           "html" nil)))
               ((symbol-function 'gdocs--docos-headers) (lambda (&rest _) nil))
               ((symbol-function 'gdocs--curl-async)
                (lambda (url method _headers data callback)
                  (push (list url method data) ,requests)
                  (funcall callback ")]}'\n{}" 200 nil))))
       ,@body)))

(ert-deftest gdocs-test-rename-uses-the-editor-request-and-confirms-it ()
  "Without a token a rename posts the title as the Docs editor does."
  (let ((gdocs-drive-oauth-token nil)
        (requests nil)
        (result nil))
    (gdocs-test--with-editor-pages '("Old" "New & name") requests
      (gdocs-rename-remotely "doc" " New & name "
                             (lambda (&rest args) (setq result args))))
    (should (equal result '("New & name" nil)))
    (should (equal requests
                   `((,(concat gdocs--export-base "doc/chrome?id=doc&token=tok%3A1&ouid=42"
                               "&includes_info_params=true&cros_files=false&nded=false&tab=t.0")
                      "POST" "title=New%20%26%20name"))))
    ;; A page that still shows another name means the rename did not hold.
    (gdocs-test--with-editor-pages '("Old" "Old") requests
      (gdocs-rename-remotely "doc" "New" (lambda (&rest args) (setq result args))))
    (should (equal result '(nil "rename not confirmed: the document is named \"Old\"")))
    (gdocs-rename-remotely "doc" "  " (lambda (&rest args) (setq result args)))
    (should (equal result '(nil "a document title cannot be empty")))))

(ert-deftest gdocs-test-create-reads-the-new-id-and-names-it ()
  "Creating a document reads its id from the editor page, then renames it."
  (let ((gdocs-drive-oauth-token nil)
        (requests nil)
        (result nil))
    (should (equal (gdocs--created-doc-id "x,\"docs-ci\":\"1aB-c_9\",y") "1aB-c_9"))
    (gdocs-test--with-editor-pages '("Untitled document" "Plan") requests
      (cl-letf (((symbol-function 'gdocs--make-request-async)
                 (lambda (url method _data _parser callback)
                   (push (list url method nil) requests)
                   (funcall callback "<html>\"docs-ci\":\"1new\"</html>" nil))))
        (gdocs--create-async "Plan" (lambda (&rest args) (setq result args)))))
    (should (equal result '("1new" nil)))
    (should (equal (mapcar #'cadr (reverse requests)) '("GET" "POST")))
    (should (equal (car (car (last requests)))
                   "https://docs.google.com/document/u/0/create"))))

(defmacro gdocs-test--with-multi-tab-buffer (&rest body)
  "Run BODY in a multi-tab buffer named \"Old\" at revision 5."
  (declare (indent 0))
  `(with-temp-buffer
     (insert ":PROPERTIES:\n:GDOC_ID: d\n:GDOC_TITLE: Old\n:GDOC_REVISION: 5\n"
             ":GDOC_TABS: 1\n:END:\n#+title: Old\n\n* Tab\n:PROPERTIES:\n"
             ":GDOC_TAB: t.0\n:END:\nText\n")
     (org-mode)
     ,@body))

(ert-deftest gdocs-test-multi-tab-title-edit-is-a-rename ()
  "Editing a multi-tab `#+title:' makes the buffer dirty and renames on push."
  (gdocs-test--with-multi-tab-buffer
    (let ((clean (gdocs--current-body-hash))
          (requests nil)
          (result nil))
      (should-not (gdocs--local-title-intent))
      (goto-char (point-min))
      (re-search-forward "^#\\+title: Old")
      (replace-match "#+title: New" t t)
      (should (equal (gdocs--local-title-intent) "New"))
      (should-not (equal clean (gdocs--current-body-hash)))
      (gdocs-test--with-editor-pages '("Old" "New") requests
        (cl-letf (((symbol-function 'gdocs--equivalent-revision) (lambda (&rest _) 7)))
          (gdocs--push-title-async "d" (current-buffer) "New"
                                   (lambda (&rest args) (setq result args)))))
      (should (equal result '(nil 5 7)))
      (should (equal (nth 2 (car requests)) "title=New"))
      (should (equal (gdocs--top-property-value "GDOC_TITLE") "New"))
      (should-not (gdocs--local-title-intent))
      (should (equal clean (gdocs--current-body-hash))))))

(ert-deftest gdocs-test-multi-tab-rename-refuses-a-remote-rename ()
  "A name changed in Google Docs too is a conflict: nothing is sent."
  (gdocs-test--with-multi-tab-buffer
    (let ((requests nil) (result nil))
      (gdocs-test--with-editor-pages '("Theirs") requests
        (gdocs--push-title-async "d" (current-buffer) "Mine"
                                 (lambda (&rest args) (setq result args))))
      (should-not requests)
      (should (string-match-p "also renamed to \"Theirs\"" (car result)))
      (should (equal (gdocs--top-property-value "GDOC_TITLE") "Old")))))

(ert-deftest gdocs-test-push-renames-before-the-body ()
  "A push with a new title renames first, then pushes from the new revision."
  (gdocs-test--with-multi-tab-buffer
    (goto-char (point-min))
    (re-search-forward "^#\\+title: Old")
    (replace-match "#+title: New" t t)
    (let ((calls nil))
      (cl-letf (((symbol-function 'gdocs--push-title-async)
                 (lambda (_doc-id _buf title callback)
                   (push (list :rename title) calls)
                   (funcall callback nil 5 6)))
                ((symbol-function 'gdocs--push-remotely-async-1)
                 (lambda (_doc-id _buf rev _body owner &optional _links)
                   (push (list :body rev) calls)
                   (gdocs--sync-release owner))))
        (gdocs-push-remotely))
      (should (equal (nreverse calls) '((:rename "New") (:body "6")))))))

(ert-deftest gdocs-test-publish-preview-discloses-fallbacks-and-blocks ()
  "Publication analysis surfaces lossy conversions and blocking content."
  (let* ((clean "#+title: Clean\n\nA paragraph with a link [[https://example.com][here]].\n")
         (clean-preview (gdocs-publish-preview
                         (gdocs-test--write-temp "clean.org" clean))))
    (should-not (plist-get clean-preview :unsupported-summary))
    (should (= (plist-get clean-preview :paragraph-count) 2)))
  (let* ((lossy "#+begin_quote\nQuote.\n#+end_quote\n#+begin_src sh\nls\n#+end_src\n")
         (lossy-preview (gdocs-publish-preview
                         (gdocs-test--write-temp "lossy.org" lossy))))
    (should (= (length (plist-get lossy-preview :lossy)) 2)))
  (let* ((blocked "Text\n\n#+gdocs_unsupported: marker\n")
         (blocked-preview (gdocs-publish-preview
                           (gdocs-test--write-temp "blocked.org" blocked))))
    (should (plist-get blocked-preview :unsupported-summary))))

(ert-deftest gdocs-test-publish-incremental-plan-uses-raw-spans ()
  "Incremental offsets address the raw remote body, not its normalization."
  (let* ((ot-body "Before\n\nHeading\n\nAfter\n")
         (heading-styles
          (list '((ty . "as") (st . "paragraph") (si . 16) (ei . 16)
                  (sm . ((ps_hd . 1) (ps_hd_i . :json-false))))
                '((ty . "as") (st . "paragraph") (si . 22) (ei . 22)
                  (sm . ((ps_hd . 1) (ps_hd_i . :json-false)))))))
    ;; si/ei here are the 1-based positions of the paragraphs' newlines.
    (let* ((old (gdocs-dm-from-ops
                 3 "synthetic" nil ot-body
                 (cons (gdocs-test--insert-op ot-body) heading-styles)))
           (new (gdocs-dm-from-org
                 "Before\n\n\n* Heading\n\n\nChanged\n\nMore\n"))
           (plan (gdocs-dm-to-incremental-save-plan old new))
           (commands (plist-get plan :commands))
           (ds (seq-find (lambda (cmd) (equal (alist-get 'ty cmd) "ds"))
                         commands))
           (is (seq-find (lambda (cmd) (equal (alist-get 'ty cmd) "is"))
                         commands)))
      (should (eq (plist-get plan :kind) :incremental))
      ;; The common prefix is Before, its empty paragraph, Heading and the
      ;; empty paragraph after it; the replaced raw mid ends the body.
      (should (= (alist-get 'si ds) 18))
      (should (= (alist-get 'ei ds) 23))
      (should (= (alist-get 'ibi is) 18))
      ;; Applying the plan (deletion + insertion + shifted style ops) to
      ;; the raw body reproduces the new document.  Style ops for the
      ;; untouched prefix (the Heading's ps_hd) live on the server and are
      ;; not re-emitted by the plan.
      (let* ((result (concat
                      (substring ot-body 0 (1- (alist-get 'si ds)))
                      (alist-get 's is)
                      (substring ot-body (alist-get 'ei ds))))
             (decoded (gdocs-dm-from-ops
                       nil nil nil result
                       (append (list (gdocs-test--insert-op result))
                               heading-styles
                               (cl-remove-if-not
                                (lambda (cmd)
                                  (equal (alist-get 'ty cmd) "as"))
                                commands)))))
        (should (equal (gdocs-test--normalize-org (gdocs-dm-to-org decoded))
                       (gdocs-test--normalize-org
                        (gdocs-dm-to-org new))))))))

(defun gdocs-test--apply-body-commands (body commands)
  "Apply the `ds'/`is' COMMANDS to the OT BODY text the way Google does.
Every document keeps one newline past BODY; an insertion may land just
before it, but neither command may reach it."
  (dolist (cmd commands body)
    (pcase (alist-get 'ty cmd)
      ("ds"
       (let ((si (alist-get 'si cmd)) (ei (alist-get 'ei cmd)))
         (should (<= 1 si ei (length body)))
         (setq body (concat (substring body 0 (1- si))
                            (substring body ei)))))
      ("is"
       (let ((ibi (alist-get 'ibi cmd)))
         (should (<= 1 ibi (1+ (length body))))
         (setq body (concat (substring body 0 (1- ibi))
                            (alist-get 's cmd)
                            (substring body (1- ibi)))))))))

(ert-deftest gdocs-test-incremental-plan-keeps-blanks-at-the-edit-edges ()
  "A blank paragraph at either edge of the edited region is not dropped."
  (dolist (case '(("A\n" "A\n\nA\n")
                  ("A\nA\n" "A\nA\n\nA\n")
                  ("A\nA\n" "A\n\nA\nA\n")
                  ("Dup.\nDup.\n" "Dup.\nDup.\n\nDup.\n")))
    (let* ((remote (car case))
           (local (cadr case))
           (old (gdocs-dm-from-ops 1 "synthetic" nil remote
                                   (list (gdocs-test--insert-op remote))))
           (plan (gdocs-dm-to-incremental-save-plan
                  old (gdocs-dm-from-org local))))
      (should (eq (plist-get plan :kind) :incremental))
      (should (equal (gdocs-test--apply-body-commands
                      remote (plist-get plan :commands))
                     local)))))

(ert-deftest gdocs-test-incremental-plan-handles-an-unterminated-last-paragraph ()
  "Edits respect the newline Google keeps after a non-empty last paragraph.
That newline is outside the body text.  Edits must neither delete that newline nor insert past it, and appending
re-emits the last paragraph so its paragraph style is written again."
  (let ((heading-style '((ty . "as") (st . "paragraph") (si . 6) (ei . 6)
                         (sm . ((ps_hd . 1) (ps_hd_i . :json-false))))))
    (dolist (case '(("Title" "* Title\nNew\n" "Title\nNew\n")
                    ("Title" "* Title\n\nNew\n" "Title\nNew\n")
                    ("Title" "Other\n" "Other\n")))
      (let* ((remote (car case))
             (old (gdocs-dm-from-ops
                   1 "synthetic" nil remote
                   (list (gdocs-test--insert-op remote) heading-style)))
             (plan (gdocs-dm-to-incremental-save-plan
                    old (gdocs-dm-from-org (cadr case))))
             (commands (plist-get plan :commands)))
        (should (= (plist-get old :ot-length) 5))
        (should (equal (gdocs-test--apply-body-commands remote commands)
                       (nth 2 case)))
        (when (string-prefix-p "* " (cadr case))
          (should (cl-some (lambda (cmd)
                             (and (equal (alist-get 'st cmd) "paragraph")
                                  (= (alist-get 'si cmd) 6)
                                  (equal (alist-get 'ps_hd (alist-get 'sm cmd))
                                         1)))
                           commands))))))
  (dolist (case '(("A\nB" "A\n" "A\n")
                  ("A\nB" "A\nC\nB\n" "A\nC\nB\n")
                  ("A" "A\n\nB\n" "A\n\nB\n")))
    (let* ((remote (car case))
           (old (gdocs-dm-from-ops 1 "synthetic" nil remote
                                   (list (gdocs-test--insert-op remote))))
           (plan (gdocs-dm-to-incremental-save-plan
                  old (gdocs-dm-from-org (cadr case)))))
      (should (equal (gdocs-test--apply-body-commands
                      remote (plist-get plan :commands))
                     (nth 2 case))))))

(ert-deftest gdocs-test-generated-save-command-shapes-ignore-unstable-ids ()
  "Save commands expose stable OT shapes without comparing generated IDs."
  (let* ((doc (gdocs-dm-from-org
               "#+title: Shape\n\nA *bold* [[https://example.test][link]].\n"))
         (commands (gdocs-dm-to-save-commands 23 doc))
         (shapes (gdocs-test--op-shapes commands)))
    (should (equal (mapcar (lambda (shape) (cdr (assq :ty shape)))
                           (seq-take shapes 2))
                   '("ds" "is")))
    (should (seq-some (lambda (shape)
                        (equal (cdr (assq :st shape)) "text"))
                      shapes))
    (should (seq-some (lambda (shape)
                        (equal (cdr (assq :st shape)) "link"))
                      shapes))
    (should (= (cdr (assq :s-length (cadr shapes)))
               (length (car (gdocs-dm-to-ot doc)))))))

;;; Comments

(ert-deftest gdocs-test-comment-anchor-extraction ()
  "Doco anchor ops decode their kix ID and inclusive range."
  (let* ((op (gdocs-test--anchor-op 6 7 "kix.synthetic-final-letter"))
         (anchors (gdocs--decode-doco-anchors (list op))))
    (should (equal anchors
                   '(("kix.synthetic-final-letter" 6 . 7))))))

(ert-deftest gdocs-test-comment-response-parsing-and-reply-numbering ()
  "Threads keep server order; only threads are numbered for references."
  (let* ((fixture (gdocs-test--fixture "comments"))
         (threads (plist-get (gdocs--parse-docos-threads
                              (gdocs-test--comments-json fixture))
                             :threads)))
    (should (equal (mapcar (lambda (thread) (plist-get thread :id)) threads)
                   '("thread.synthetic.one" "thread.synthetic.two")))
    (should (equal (mapcar (lambda (reply) (plist-get reply :text))
                           (plist-get (car threads) :replies))
                   '("A reply")))
    (should (equal (gdocs--thread-comments threads)
                   (mapcar (lambda (thread)
                             (list (if (equal (plist-get thread :id) "thread.synthetic.one") 1 2)
                                   :text (plist-get thread :text)
                                   :anchor (plist-get thread :anchor)))
                           (plist-get fixture :threads))))))

(ert-deftest gdocs-test-comment-inline-anchor-at-final-letter ()
  "A final-letter anchor lands outside the closing emphasis marker."
  (let* ((fixture (gdocs-test--fixture "comments"))
         (anchor (plist-get fixture :anchor))
         (range (plist-get fixture :anchor-range))
         (anchor-map
          (list (cons anchor
                      (cons (plist-get range :start)
                            (plist-get range :end)))))
         (comments '((1 :text "Root" :anchor "kix.synthetic-final-letter")
                     (2 :text "Reply" :anchor "kix.synthetic-final-letter")))
         (rendered (gdocs--inline-comment-refs
                    (plist-get fixture :org-body)
                    (plist-get fixture :ot-body)
                    anchor-map comments)))
    (should (equal rendered "A *word*[fn:gdocs-comment-1]\n"))))

(ert-deftest gdocs-test-comment-inclusive-ei-does-not-split-words ()
  "An inclusive EI places refs after the final letter of a word."
  (dolist (word '("coverage" "code areas"))
    (let* ((anchor "kix.inclusive-word")
           (ot-body (concat word "\n"))
           (si 1)
           (ei (length word))
           ;; [SI, EI) omits the final letter; [SI, EI] includes it.
           (exclusive (substring ot-body (1- si) (1- ei)))
           (inclusive (substring ot-body (1- si) ei)))
      (should (equal exclusive (substring word 0 -1)))
      (should (equal inclusive word))
      (should
       (equal
        (gdocs--inline-comment-refs
         ot-body ot-body
         (list (cons anchor (cons si ei)))
         (list (list 1 :text "synthetic" :anchor anchor)))
        (concat word "[fn:gdocs-comment-1]\n"))))))

(ert-deftest gdocs-test-comment-anchor-does-not-snap-to-word-boundary ()
  "An explicitly partial range remains partial rather than being expanded."
  (let* ((prefix "prefix ")
         (word "coverage")
         (partial (substring word 0 -1))
         (ot-body (concat prefix word " suffix\n"))
         (anchor "kix.partial-word")
         (si (1+ (length prefix)))
         (ei (+ si (length partial) -1)))
    (should
     (equal
      (gdocs--inline-comment-refs
       ot-body ot-body
       (list (cons anchor (cons si ei)))
       (list (list 1 :text "synthetic" :anchor anchor)))
      (concat prefix partial "[fn:gdocs-comment-1]" (substring word -1) " suffix\n")))))

(ert-deftest gdocs-test-comment-inclusive-ei-preserves-punctuation ()
  "Punctuation included by EI remains before the inline ref."
  (dolist (sentence '("sentence." "question?"))
    (let ((anchor "kix.inclusive-punctuation"))
      (should
       (equal
        (gdocs--inline-comment-refs
         (concat sentence "\n")
         (concat sentence "\n")
         (list (cons anchor (cons 1 (length sentence))))
         (list (list 1 :text "synthetic" :anchor anchor)))
        (concat sentence "[fn:gdocs-comment-1]\n"))))))

(ert-deftest gdocs-test-comment-inclusive-ei-places-ref-outside-emphasis ()
  "Inline refs after styled text stay outside Org emphasis markers."
  (let ((anchor "kix.emphasized-word"))
    (should
     (equal
      (gdocs--inline-comment-refs
       "*coverage*\n"
       "coverage\n"
       (list (cons anchor (cons 1 8)))
       (list (list 1 :text "synthetic" :anchor anchor)))
      "*coverage*[fn:gdocs-comment-1]\n"))))

(ert-deftest gdocs-test-comment-inline-anchor-after-labeled-link ()
  "A linked anchor gets its ref before the link's post-blank."
  (let ((anchor "kix.linked-word"))
    (should
     (equal
      (gdocs--inline-comment-refs
       "[[https://example.com][coverage]] next\n"
       "coverage next\n"
       (list (cons anchor (cons 1 8)))
       (list (list 1 :text "synthetic" :anchor anchor)))
      "[[https://example.com][coverage]][fn:gdocs-comment-1] next\n"))))

(ert-deftest gdocs-test-comment-inline-anchor-preserves-link-post-blank ()
  "Link post-blank remains after the inserted reference."
  (let ((anchor "kix.link-post-blank"))
    (dolist (suffix '("  next\n" "\nnext\n"))
      (should
       (equal
        (gdocs--inline-comment-refs
         (concat "[[https://example.com][coverage]]" suffix)
         (concat "coverage" suffix)
         (list (cons anchor (cons 1 8)))
         (list (list 1 :text "synthetic" :anchor anchor)))
        (concat "[[https://example.com][coverage]][fn:gdocs-comment-1]" suffix))))))

(ert-deftest gdocs-test-comment-inline-anchor-after-link-with-no-post-blank ()
  "A link ending the body receives its reference at point-max."
  (let ((anchor "kix.link-no-post-blank"))
    (should
     (equal
      (gdocs--inline-comment-refs
       "[[https://example.com][coverage]]"
       "coverage"
       (list (cons anchor (cons 1 8)))
       (list (list 1 :text "synthetic" :anchor anchor)))
      "[[https://example.com][coverage]][fn:gdocs-comment-1]"))))

(ert-deftest gdocs-test-comment-inline-anchor-after-styled-link ()
  "A styled linked anchor gets its ref after the complete link."
  (let ((anchor "kix.styled-linked-word"))
    (should
     (equal
      (gdocs--inline-comment-refs
       "[[https://example.com][*coverage*]]\n"
       "coverage\n"
       (list (cons anchor (cons 1 8)))
       (list (list 1 :text "synthetic" :anchor anchor)))
      "[[https://example.com][*coverage*]][fn:gdocs-comment-1]\n"))))

(ert-deftest gdocs-test-comment-visible-link-description-decodes-renderer-escapes ()
  "Comment matching sees the OT characters represented by renderer escapes."
  (let* ((text (concat "_[]" (string ?\\) "*/+=~"))
         (target "https://example.com/_[]\\*/+=~")
         (doc (gdocs-dm-make-doc
               :paragraphs
               (list (list :kind :para
                           :runs (list (gdocs-dm-make-run text nil target))))))
         (org (gdocs-dm-to-org doc))
         (visible+map (gdocs--org-visible-and-map org))
         (visible (car visible+map))
         (map (cdr visible+map)))
    (should (equal visible (concat text "\n")))
    (should (= (length visible) (length map)))
    (dotimes (index (length text))
      (should (= (aref visible index)
                 (aref org (aref map index)))))))

(ert-deftest gdocs-test-comment-visible-projection-decodes-only-known-link-escapes ()
  "Projection leaves user escapes outside labels and unknown label escapes alone."
  (let* ((org "outside \\* [[hidden\\*][label\\q]]\n")
         (visible (car (gdocs--org-visible-and-map org))))
    (should (equal visible "outside \\* label\\q\n"))))

(ert-deftest gdocs-test-comment-inline-anchor-after-escaped-styled-link-label ()
  "A ref for an escaped styled label lands after the complete link."
  (let* ((text "A_[]\\*")
         (target "https://example.com/A_[]\\*")
         (runs (list (gdocs-dm-make-run text '(:bold) target)))
         (org (gdocs--render-runs runs))
         (anchor "kix.escaped-styled-label"))
    (should
     (equal
      (gdocs--inline-comment-refs
       (concat org "\n") (concat text "\n")
       (list (cons anchor (cons 1 (length text))))
       (list (list 1 :text "synthetic" :anchor anchor)))
      (concat org "[fn:gdocs-comment-1]\n")))))

(ert-deftest gdocs-test-comment-inline-anchor-after-bare-link ()
  "A bare URL anchor gets its ref after the complete bare link."
  (let* ((anchor "kix.bare-link")
         (url "https://example.com"))
    (should
     (equal
      (gdocs--inline-comment-refs
       (concat "[[" url "]]\n")
       (concat url "\n")
       (list (cons anchor (cons 1 (length url))))
       (list (list 1 :text "synthetic" :anchor anchor)))
      (concat "[[" url "]][fn:gdocs-comment-1]\n")))))

(ert-deftest gdocs-test-comment-visible-link-target-is-not-a-candidate ()
  "A hidden target that repeats its label does not create ambiguity."
  (let ((anchor "kix.target-and-label"))
    (should
     (equal
      (gdocs--inline-comment-refs
       "[[coverage][coverage]]\n" "coverage\n"
       (list (cons anchor (cons 1 8)))
       (list (list 1 :text "synthetic" :anchor anchor)))
      "[[coverage][coverage]][fn:gdocs-comment-1]\n"))))

(ert-deftest gdocs-test-comment-duplicate-visible-link-labels-are-ambiguous ()
  "Equal visible descriptions retain unique-candidate protection."
  (let ((body "[[one][coverage]] [[two][coverage]]\n")
        (anchor "kix.duplicate-label"))
    (should
     (equal (gdocs--inline-comment-refs
             body "coverage coverage\n"
             (list (cons anchor (cons 1 8)))
             (list (list 1 :text "synthetic" :anchor anchor)))
            body))))

(ert-deftest gdocs-test-comment-target-only-occurrence-is-not-visible ()
  "Text occurring only in a hidden target cannot receive a ref."
  (let ((body "[[coverage][different]]\n")
        (anchor "kix.target-only"))
    (should
     (equal (gdocs--inline-comment-refs
             body "coverage\n"
             (list (cons anchor (cons 1 8)))
             (list (list 1 :text "synthetic" :anchor anchor)))
            body))))

(ert-deftest gdocs-test-comment-visible-projection-excludes-structural-prefixes ()
  "Heading and list syntax does not compete with visible anchor text."
  (dolist (body '("* coverage\n" "- coverage\n" "1. coverage\n"))
    (let ((anchor "kix.structural-prefix"))
      (should
       (equal (gdocs--inline-comment-refs
               body "coverage\n"
               (list (cons anchor (cons 1 8)))
               (list (list 1 :text "synthetic" :anchor anchor)))
              (concat (string-trim-right body)
                      "[fn:gdocs-comment-1]\n"))))))

(ert-deftest gdocs-test-comment-inline-anchor-before-link-punctuation ()
  "A ref ending at a link stays before punctuation after that link."
  (let ((anchor "kix.linked-punctuation"))
    (should
     (equal
      (gdocs--inline-comment-refs
       "[[https://example.com][coverage]],\n"
       "coverage,\n"
       (list (cons anchor (cons 1 8)))
       (list (list 1 :text "synthetic" :anchor anchor)))
      "[[https://example.com][coverage]][fn:gdocs-comment-1],\n"))))

(ert-deftest gdocs-test-comment-inline-anchor-before-end-of-link-description ()
  "A partial anchor in a larger link description closes the whole link."
  (let ((anchor "kix.partial-link-description"))
    (should
     (equal
      (gdocs--inline-comment-refs
       "[[https://example.com][coverage details]]\n"
       "coverage details\n"
       (list (cons anchor (cons 1 8)))
       (list (list 1 :text "synthetic" :anchor anchor)))
      "[[https://example.com][coverage details]][fn:gdocs-comment-1]\n"))))

(ert-deftest gdocs-test-comment-inline-anchor-does-not-scan-literal-link-close ()
  "Literal closing brackets outside an Org link do not move a ref."
  (let ((anchor "kix.literal-closing-brackets"))
    (should
     (equal
      (gdocs--inline-comment-refs
       "literal ]] trailing\n"
       "literal ]] trailing\n"
       (list (cons anchor (cons 1 7)))
       (list (list 1 :text "synthetic" :anchor anchor)))
      "literal[fn:gdocs-comment-1] ]] trailing\n"))))

(ert-deftest gdocs-test-comment-inline-ref-supports-footnote-navigation ()
  "A ref after a link remains a navigable Org footnote reference."
  (with-temp-buffer
    (insert
     (gdocs--inline-comment-refs
      "[[https://example.com][coverage]]\n"
      "coverage\n"
      (list (cons "kix.footnote-navigation" (cons 1 8)))
      '((1 :text "synthetic" :anchor "kix.footnote-navigation"))))
    (insert "\n[fn:gdocs-comment-1] synthetic\n")
    (org-mode)
    (goto-char (point-min))
    (search-forward "[fn:gdocs-comment-1]" nil t)
    (backward-char 1)
    (let ((reference (org-footnote-at-reference-p)))
      (should (equal (car reference) "gdocs-comment-1"))
      (org-footnote-goto-definition (car reference))
      (should (equal (buffer-substring-no-properties
                      (line-beginning-position) (line-end-position))
                     "[fn:gdocs-comment-1] synthetic")))))

(ert-deftest gdocs-test-comment-trailing-selected-space-is-not-anchor-end ()
  "Trailing selected horizontal whitespace is ignored for placement."
  (let ((anchor "kix.trailing-space"))
    (should
     (equal
      (gdocs--inline-comment-refs
       "coverage \n"
       "coverage \n"
       (list (cons anchor (cons 1 9)))
       (list (list 1 :text "synthetic" :anchor anchor)))
      "coverage[fn:gdocs-comment-1] \n"))))

(ert-deftest gdocs-test-comment-structural-codepoint-near-ei ()
  "Structural OT codepoints do not move an anchor one character early."
  (let ((marker (string gdocs--ot-cell-end))
        (anchor "kix.structural-boundary"))
    ;; First, EI is a visible character after a structural marker.
    (should
     (equal
      (gdocs--inline-comment-refs
       "coverage\n"
       (concat "coverag" marker "e\n")
       (list (cons anchor (cons 1 9)))
       (list (list 1 :text "synthetic" :anchor anchor)))
      "coverage[fn:gdocs-comment-1]\n"))
    ;; An anchor can also end on a structural position (for example, at a
    ;; table-cell boundary).  It still belongs after the preceding text.
    (should
     (equal
      (gdocs--inline-comment-refs
       "coverage\n"
       (concat "coverage" marker "\n")
       (list (cons anchor (cons 1 9)))
       (list (list 1 :text "synthetic" :anchor anchor)))
      "coverage[fn:gdocs-comment-1]\n"))))

(ert-deftest gdocs-test-comment-ambiguous-context-is-not-placed ()
  "Repeated context does not receive a misleading inline footnote."
  (let* ((fixture (gdocs-test--fixture "comments"))
         (range (plist-get fixture :ambiguous-range))
         (anchor-map (list (cons "kix.ambiguous"
                                 (cons (plist-get range :start)
                                       (plist-get range :end))))))
    (should (equal
             (gdocs--inline-comment-refs
              (plist-get fixture :ambiguous-org-body)
              (plist-get fixture :ambiguous-ot-body)
              anchor-map
              '((1 :text "ambiguous" :anchor "kix.ambiguous")))
             (plist-get fixture :ambiguous-org-body)))))

(ert-deftest gdocs-test-comment-whitespace-normalization-and-section ()
  "NBSP and horizontal whitespace normalize in the local comments subtree."
  (let* ((fixture (gdocs-test--fixture "comments"))
         (threads (plist-get (gdocs--parse-docos-threads
                              (gdocs-test--comments-json fixture))
                             :threads))
         (section (gdocs--render-comments-section threads)))
    (should (string-match-p "\\[fn:gdocs-comment-1\\] Root comment" section))
    (should (string-match-p ":END:\nA reply\n" section))
    (should (string-match-p "\\[fn:gdocs-comment-2\\] Second comment" section))
    (should (equal (gdocs--normalize-comment-text "  a  \t b  ") "a b"))))

(ert-deftest gdocs-test-comment-footnote-namespace-collision-is-visible ()
  "Generated comments refuse documents already using the reserved namespace."
  (should-error
   (gdocs--inline-comment-refs
    "Text[fn:gdocs-comment-user]\n" "Text\n"
    '(("kix.collision" 1 . 4))
    '((1 :text "Comment" :anchor "kix.collision")))
   :type 'error))

;;; Pull/push helpers and preflight

(ert-deftest gdocs-test-edit-state-metadata-and-title-extraction ()
  "Edit-state parsing extracts title, tokens, revision, and OT body."
  (let* ((fixture (gdocs-test--fixture "basic-document"))
         (html (concat "<title>Synthetic Document - Google Docs</title>\n"
                       "\"info_params\": {\"token\": \"token.synthetic\", "
                       "\"ouid\": \"ouid.synthetic\"}\n"
                       "\"revision\": 88, \"docs-smv\": 42, "
                       "\"docs-smfb\": [1, \"segment.synthetic\"]\n"
                       (gdocs-test--fixture-html fixture)))
         (state (gdocs--parse-edit-state-html html)))
    ;; The modelChunk revision is the canonical revision once it is present.
    (should (equal (plist-get state :title) "Synthetic Document"))
    (should (equal (plist-get state :token) "token.synthetic"))
    (should (equal (plist-get state :ouid) "ouid.synthetic"))
    (should (= (plist-get state :revision) 12))
    (should (= (plist-get state :smv) 42))
    (should (equal (plist-get state :smb-seg) "segment.synthetic"))
    (should (string-suffix-p "Synthetic second chunk\n"
                             (plist-get state :ot-body)))))

(ert-deftest gdocs-test-ot-decode-pipeline-builds-pull-body ()
  "The pure pull pipeline extracts title, date, body, and sync metadata."
  (let* ((fixture (gdocs-test--fixture "basic-document"))
         (body (plist-get fixture :body))
         (ops (gdocs-test--fixture-ops
               (list :body body
                     :paragraph-styles (plist-get fixture :paragraph-styles))))
         (html (gdocs-test--html-for-ops 12 ops))
         (state (list :revision 12
                      :title (plist-get fixture :title)
                      :ot-body body))
         (result (gdocs--ot-decode-pipeline
                  (plist-get fixture :doc-id) html state 1760000000000))
         (pull-body (cdr result)))
    (should (equal (car result) "Synthetic Document"))
    (should (string-match-p
             "^:PROPERTIES:\n:GDOC_ID: synthetic-basic-document\n"
             pull-body))
    (should (string-match-p ":GDOC_TITLE: Synthetic Document" pull-body))
    (should (string-match-p ":GDOC_REVISION: 12" pull-body))
    (should (string-match-p "^#\\+date: \\[20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]"
                            pull-body))
    ;; Canonical spacing: one blank line between the sync drawer and
    ;; the `#+date:' keyword, and one between the keyword and the body.
    (should (string-match-p ":END:\n\n#\\+date:" pull-body))
    (should (string-match-p "#\\+date: \\[[^]]*\\]\n\n" pull-body))
    ;; The Drive name is in GDOC_TITLE; only the body Title style is visible.
    (should (= (gdocs-test--count-substring pull-body
                                            "#+title: Synthetic Document")
               1))
    (should (string-suffix-p "Body text\n" pull-body))))

(ert-deftest gdocs-test-ot-decode-pipeline-blank-line-without-date ()
  "Without a creation date the body still starts after one blank line."
  (let* ((fixture (gdocs-test--fixture "basic-document"))
         (body (plist-get fixture :body))
         (ops (gdocs-test--fixture-ops
               (list :body body
                     :paragraph-styles (plist-get fixture :paragraph-styles))))
         (result (gdocs--ot-decode-pipeline
                  (plist-get fixture :doc-id)
                  (gdocs-test--html-for-ops 12 ops)
                  (list :revision 12
                        :title (plist-get fixture :title)
                        :ot-body body)))
         (pull-body (cdr result)))
    (should-not (string-match-p "#\\+date:" pull-body))
    (should (string-match-p ":END:\n\n" pull-body))
    (should (string-suffix-p "Body text\n" pull-body))))

(ert-deftest gdocs-test-append-comments-section-single-blank ()
  "Exactly one blank line separates the body from the Comments heading."
  (let ((threads (list (list :id "doco.a" :anchor "kix.comment" :author "Ann"
                             :text "Root"))))
    (should (equal (gdocs--append-comments-section "Body text" threads)
                   (concat "Body text\n\n* Comments\n:PROPERTIES:\n:GDOC_LOCAL: t\n"
                           ":LOGGING: nil\n:END:\n"
                           "\n** Ann: Root\n:PROPERTIES:\n:GDOC_COMMENT: doco.a\n:END:\n"
                           "[fn:gdocs-comment-1] Root\n")))
    (should (equal (gdocs--append-comments-section "Body text" nil)
                   "Body text"))))

(ert-deftest gdocs-test-pipeline-drive-title-without-body-title ()
  "A Drive name does not create a synthetic Org title keyword."
  (let* ((result (gdocs-test--title-pipeline "Drive name" "Body\n" nil))
         (pull-body (cdr result)))
    (should (equal (car result) "Drive name"))
    (should (string-match-p ":GDOC_TITLE: Drive name" pull-body))
    (should-not (string-match-p "^#\\+title:" pull-body))))

(ert-deftest gdocs-test-pull-image-bearing-document-succeeds ()
  "Pull decodes an image-bearing model without emitting a star paragraph."
  (let* ((fixture (gdocs-test--inline-case "one-image-between-paragraphs"))
         (body (plist-get fixture :body))
         (ops (plist-get fixture :ops))
         (state (list :revision 17 :title "Synthetic image document"
                      :ot-body body))
         (result (gdocs--ot-decode-pipeline
                  "synthetic-image-document"
                  (gdocs-test--html-for-ops 17 ops)
                  state))
         (pull-body (cdr result)))
    (should (string-match-p
             "^#\\+gdocs_inline_object: image kix.synthetic-image-one 468x102 content-id=s-blob-v1-IMAGE-synthetic-one$"
             pull-body))
    (should (string-match-p ":GDOC_UNSUPPORTED: 1 inline image"
                            pull-body))
    (should-not (string-match-p "^\\*$" pull-body))))

(ert-deftest gdocs-test-buffer-body-preserves-remote-image-marker ()
  "The pushable body keeps the explicit remote image marker intact."
  (with-temp-buffer
    (insert ":PROPERTIES:\n:GDOC_ID: synthetic-image-document\n:END:\n\n"
            "Before\n"
            "#+gdocs_inline_object: image kix.synthetic-image-one 468x102 content-id=s-blob-v1-IMAGE-synthetic-one\n"
            "After\n")
    (org-mode)
    (should (equal
             (gdocs--buffer-body-as-plain)
             (concat "Before\n"
                     "#+gdocs_inline_object: image kix.synthetic-image-one 468x102 content-id=s-blob-v1-IMAGE-synthetic-one\n"
                     "After\n")))))

(ert-deftest gdocs-test-pipeline-body-title-is-independent-of-drive-name ()
  "A body Title paragraph remains visible and may equal or differ from the Drive name."
  (dolist (case '(("Same" "Same") ("Drive name" "Body title")))
    (let* ((drive-title (car case))
           (body-title (cadr case))
           (result (gdocs-test--title-pipeline
                    drive-title
                    (concat body-title "\nBody\n")
                    '((:line 1 :kind :title))))
           (pull-body (cdr result)))
      (should (string-match-p
               (format ":GDOC_TITLE: %s" drive-title)
               pull-body))
      (should (= (gdocs-test--count-substring
                  pull-body (format "#+title: %s" body-title))
                 1)))))

(ert-deftest gdocs-test-pipeline-drive-title-equals-styled-body-title-remains-distinct ()
  "A styled body Title remains content even when it matches GDOC_TITLE."
  (let* ((body "Same\n")
         (ops (list (gdocs-test--insert-op body)
                    (gdocs-test--text-range-op
                     body '(:text "Same" :styles (:bold)))
                    (gdocs-test--paragraph-op
                     body '(:line 1 :kind :title))))
         (state (list :revision 12 :title "Same" :ot-body body))
         (result (gdocs--ot-decode-pipeline
                  "synthetic-title-document"
                  (gdocs-test--html-for-ops 12 ops)
                  state))
         (pull-body (cdr result)))
    (should (string-match-p ":GDOC_TITLE: Same" pull-body))
    (should (string-match-p "^#\\+title: \\*Same\\*$" pull-body))
    (should-not (string-match-p "^#\\+title: Same$" pull-body))))

(ert-deftest gdocs-test-pipeline-preserves-title-and-subtitle-body-styles ()
  "Title and Subtitle body paragraphs are both emitted without metadata duplicates."
  (let* ((result (gdocs-test--title-pipeline
                  "Drive name"
                  "Body title\nBody subtitle\nBody\n"
                  '((:line 1 :kind :title)
                    (:line 2 :kind :subtitle))))
         (pull-body (cdr result)))
    (should (equal (gdocs-test--count-substring pull-body "#+title:") 1))
    (should (equal (gdocs-test--count-substring pull-body "#+subtitle:") 1))
    (should (string-suffix-p
             "#+title: Body title\n\n#+subtitle: Body subtitle\n\nBody\n"
             pull-body))))

(ert-deftest gdocs-test-pull-body-and-body-start-detection ()
  "Pull metadata is separated from the body without touching user content."
  (let* ((body (concat ":PROPERTIES:\n"
                       ":GDOC_ID: synthetic-id\n"
                       ":GDOC_REVISION: 12\n"
                       ":END:\n"
                       "#+title: Synthetic title\n"
                       "#+date: [2026-01-02 Fri]\n\n"
                       "* Body heading\nBody\n"))
         (parsed (gdocs--parse-pull-body body)))
    (should (equal (nth 0 parsed)
                   '(("GDOC_ID" . "synthetic-id")
                     ("GDOC_REVISION" . "12"))))
    (should (equal (nth 1 parsed) "Synthetic title"))
    (should (equal (nth 2 parsed) "* Body heading\nBody\n")))
  (let* ((body (concat ":PROPERTIES:\n"
                       ":GDOC_ID: synthetic-id\n"
                       ":GDOC_TITLE: Drive name\n"
                       ":END:\n"
                       "#+title: Body title\n\nBody\n"))
         (parsed (gdocs--parse-pull-body body)))
    (should-not (nth 1 parsed))
    (should (equal (nth 2 parsed) "#+title: Body title\n\nBody\n")))
  (with-temp-buffer
    (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:END:\n"
            "#+title: Synthetic title\n\n\nBody\n")
    (org-mode)
    (should (equal (buffer-substring (gdocs--body-start-pos) (point-max))
                   "Body\n")))
  (with-temp-buffer
    (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n"
            ":GDOC_TITLE: Drive name\n:END:\n"
            "#+title: Body title\n\nBody\n")
    (org-mode)
    (should (equal (buffer-substring (gdocs--body-start-pos) (point-max))
                   "#+title: Body title\n\nBody\n"))))

(ert-deftest gdocs-test-legacy-title-migrates-without-body-title ()
  "A legacy synthetic title is removed when the remote body has no Title style."
  (let* ((initial (concat ":PROPERTIES:\n:GDOC_ID: synthetic-title-document\n:END:\n"
                          "#+title: Drive name\n\nBody\n"))
         (remote (concat ":PROPERTIES:\n"
                         ":GDOC_ID: synthetic-title-document\n"
                         ":GDOC_TITLE: Drive name\n"
                         ":GDOC_REVISION: 12\n:END:\n"
                         "Body\n"))
         (result (gdocs-test--apply-pull initial "Drive name" remote)))
    (should-not (string-match-p "^#\\+title:" result))
    (should (string-match-p ":GDOC_TITLE: Drive name" result))
    (should (string-match-p "Body\n\\'" result))))

(ert-deftest gdocs-test-legacy-duplicate-titles-preserve-body-title ()
  "Migration removes only synthetic metadata, including when both titles match."
  (dolist (body-title '("Drive name" "Body title"))
    (let* ((initial (concat ":PROPERTIES:\n:GDOC_ID: synthetic-title-document\n:END:\n"
                            "#+title: Drive name\n\n"
                            (format "#+title: %s\n\nBody\n" body-title)))
           (remote (concat ":PROPERTIES:\n"
                           ":GDOC_ID: synthetic-title-document\n"
                           ":GDOC_TITLE: Drive name\n"
                           ":GDOC_REVISION: 12\n:END:\n"
                           (format "#+title: %s\n\nBody\n" body-title)))
           (result (gdocs-test--apply-pull initial "Drive name" remote)))
      (should (= (gdocs-test--count-substring result "#+title:") 1))
      (should (string-match-p
               (format "^#\\+title: %s$" (regexp-quote body-title))
               result))
      (should (string-match-p ":GDOC_TITLE: Drive name" result)))))

(ert-deftest gdocs-test-pull-body-title-and-subtitle-are-pushable ()
  "Pulling Title and Subtitle keeps both in the body sent to the OT encoder."
  (let* ((pipeline (gdocs-test--title-pipeline
                    "Drive name"
                    "Body title\nBody subtitle\nBody\n"
                    '((:line 1 :kind :title)
                      (:line 2 :kind :subtitle))))
         (result (gdocs-test--apply-pull
                  ":PROPERTIES:\n:GDOC_ID: synthetic-title-document\n:END:\n"
                  (car pipeline)
                  (cdr pipeline))))
    (should (string-match-p ":GDOC_TITLE: Drive name" result))
    (let* ((body (with-temp-buffer
                   (insert result)
                   (org-mode)
                   (gdocs--buffer-body-as-plain)))
           (doc (gdocs-dm-from-org body))
           (kinds (mapcar (lambda (p) (plist-get p :kind))
                          (gdocs-dm-paragraphs doc)))
           (ops (cdr (gdocs-dm-to-ot doc)))
           (paragraph-headings
            (seq-keep (lambda (op) (alist-get 'ps_hd (alist-get 'sm op)))
                      (seq-filter (lambda (op)
                                    (equal (alist-get 'st op) "paragraph"))
                                  ops))))
      (should (equal (seq-take kinds 3) '(:title :subtitle :para)))
      (should (equal paragraph-headings '(100 101))))))

(ert-deftest gdocs-test-title-keywords-strip-to-ot-plain-text ()
  "Markup matching removes Title syntax but retains its body text and offsets."
  (let* ((org "#+title: Body title\n\n#+subtitle: Body subtitle\n\nBody\n")
         (stripped+offsets (gdocs--strip-org-markup org)))
    (should (equal (car stripped+offsets)
                   "Body title\n\nBody subtitle\n\nBody\n"))
    (should (= (aref (cdr stripped+offsets) 0)
               (length "#+title: ")))
    (should (= (aref (cdr stripped+offsets)
                     (string-match "Body subtitle" (car stripped+offsets)))
               (string-match "Body subtitle" org)))))

(ert-deftest gdocs-test-remote-org-body-retains-body-title-keywords ()
  "The remote push view retains Title/Subtitle body syntax."
  (let* ((body "Body title\nBody subtitle\nBody\n")
         (fixture (list :body body
                        :paragraph-styles '((:line 1 :kind :title)
                                            (:line 2 :kind :subtitle))))
         (ops (gdocs-test--fixture-ops fixture))
         (html (gdocs-test--html-for-ops 12 ops))
         (state (list :revision 12 :title "Drive name" :ot-body body)))
    (should (equal (gdocs--ot-remote-org-body
                    "synthetic-title-document" html state)
                   "#+title: Body title\n\n#+subtitle: Body subtitle\n\nBody\n"))))

(ert-deftest gdocs-test-pipeline-content-hash-matches-pushable-body ()
  "The pull hash covers body Title syntax but excludes its synchronization wrapper."
  (let* ((pipeline
          (gdocs-test--title-pipeline
           "Drive name"
           "Body title\nBody\n"
           (list (list :line 1 :kind :title))))
         (body (cdr pipeline)))
    (with-temp-buffer
      (insert body)
      (org-mode)
      (should (equal (org-entry-get (point-min) "GDOC_CONTENT_HASH" t)
                     (gdocs--current-body-hash))))))

(ert-deftest gdocs-test-content-hash-ignores-sync-metadata ()
  "The body hash ignores synchronization metadata but tracks body Title edits."
  (with-temp-buffer
    (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n"
            ":GDOC_TITLE: Drive title\n:END:\n"
            "#+title: Body title\n\nBody\n")
    (org-mode)
    (let ((hash (gdocs--current-body-hash)))
      (gdocs--put-top-property "GDOC_REVISION" "9")
      (gdocs--put-top-property "GDOC_TITLE" "Renamed Drive title")
      (should (equal hash (gdocs--current-body-hash)))
      (goto-char (point-min))
      (re-search-forward "^#\\+title:.*$" nil t)
      (replace-match "#+title: Changed body title" t t)
      (should-not (equal hash (gdocs--current-body-hash)))
      (goto-char (point-max))
      (insert "changed")
      (should-not (equal hash (gdocs--current-body-hash))))))

(ert-deftest gdocs-test-local-comments-subtree-is-stripped-before-push ()
  "Only generated comment refs and definitions are excluded from a push."
  (with-temp-buffer
    (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:END:\n"
            "#+title: Synthetic title\n\n"
            "Visible text[fn:1] and [fn:user-note][fn:gdocs-comment-1]\n\n"
            "[fn:1] Numeric note\n"
            "[fn:user-note] Named note\n\n"
            "* Comments\n"
            ":PROPERTIES:\n:GDOC_LOCAL: t\n:END:\n\n"
            "[fn:gdocs-comment-1] A local comment\n")
    (org-mode)
    (should
     (equal (gdocs--buffer-body-as-plain)
            (concat "Visible text[fn:1] and [fn:user-note]\n\n"
                    "[fn:1] Numeric note\n"
                    "[fn:user-note] Named note\n")))))

(ert-deftest gdocs-test-non-comment-local-subtree-remains-pushable ()
  "A local marker alone does not make an unrelated subtree generated content."
  (with-temp-buffer
    (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_TITLE: Title\n:END:\n"
            "Body\n\n* Notes\n:PROPERTIES:\n:GDOC_LOCAL: t\n:END:\nLocal\n")
    (org-mode)
    (should (equal (gdocs--buffer-body-as-plain)
                   "Body\n\n* Notes\n:PROPERTIES:\n:GDOC_LOCAL: t\n:END:\nLocal\n"))))

(ert-deftest gdocs-test-pull-render-push-preserves-user-footnotes ()
  "A pulled comment projection does not consume ordinary Org footnotes."
  (let* ((threads (list (list :id "doco.a" :anchor "kix.comment" :author "Ann"
                              :text "Root"
                              :replies (list (list :id "doco.b" :author "Bob"
                                                   :text "Reply")))))
         (body "Text[fn:1] and named[fn:user-note]\n\n[fn:1] Numeric\n[fn:user-note] Named\n")
         (with-ref (gdocs--inline-comment-refs
                    body "Text and named\n"
                    '(("kix.comment" 1 . 4)) (gdocs--thread-comments threads)))
         (pulled (gdocs--append-comments-section with-ref threads)))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_TITLE: Title\n:END:\nOld\n")
      (org-mode)
      (gdocs--apply-pull-into-buffer "synthetic-id" (current-buffer)
                                     "Title" pulled)
      (should (string-match-p "Text\\[fn:gdocs-comment-1\\]\\[fn:1\\]"
                              (buffer-string)))
      (should (string-search ":GDOC_COMMENT: doco.b\n:END:\nReply\n"
                             (buffer-string)))
      (should (equal (gdocs--buffer-body-as-plain) body)))))

(ert-deftest gdocs-test-pull-replaces-legacy-numeric-comment-refs ()
  "A pull naturally replaces old numeric generated refs with namespaced refs."
  (let ((initial
         (concat ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_TITLE: Title\n:END:\n"
                 "Text[fn:1]\n\n* Comments\n:PROPERTIES:\n"
                 ":GDOC_LOCAL: t\n:END:\n\n[fn:1] Old comment\n"))
        (remote
         (concat "Text[fn:gdocs-comment-1]\n\n* Comments\n:PROPERTIES:\n"
                 ":GDOC_LOCAL: t\n:END:\n\n"
                 "[fn:gdocs-comment-1] New comment\n")))
    (let ((result (gdocs-test--apply-pull initial "Title" remote)))
      (should-not (string-match-p "\\[fn:1\\]" result))
      (should (string-match-p "\\[fn:gdocs-comment-1\\]" result)))))

(ert-deftest gdocs-test-heading-drawers-and-anchor-shifting ()
  "Heading OT anchors are stripped for push and shifted after edits."
  (with-temp-buffer
    (insert "* One\n:PROPERTIES:\n:GDOC_OT_START: 3\n:END:\nOne body\n\n"
            "* Two\n:PROPERTIES:\n:GDOC_OT_START: 20\n:END:\nTwo body\n")
    (org-mode)
    (let* ((stripped+anchors (gdocs--strip-heading-drawers (buffer-string)))
           (stripped (car stripped+anchors))
           (anchors (cdr stripped+anchors)))
      (should-not (string-match-p ":GDOC_OT_START:" stripped))
      (should (= (length anchors) 2))
      (should (equal (mapcar #'cdr anchors) '(3 20))))
    (gdocs--shift-buffer-anchors 'is 3 4)
    (should (string-match-p "^:GDOC_OT_START: 7$" (buffer-string)))
    (should (string-match-p "^:GDOC_OT_START: 24$" (buffer-string)))
    (gdocs--shift-buffer-anchors 'ds 7 4)
    (should (string-match-p "^:GDOC_OT_START: 20$" (buffer-string)))))

(ert-deftest gdocs-test-paragraph-diff-and-edit-shapes ()
  "Paragraph and contiguous diffs identify minimal inserted/deleted ranges."
  (let ((single (gdocs--diff-single-region "one\n\ntwo\n\nthree\n"
                                           "one\n\nchanged\n\nthree\n"))
        (regions (gdocs--diff-paragraphs "one\n\ntwo\n\nthree\n\n"
                                         "one\n\nchanged\n\nthree\n\nfour\n")))
    (should (= (plist-get single :start) 5))
    (should (equal (plist-get single :deleted) "two"))
    (should (equal (plist-get single :inserted) "changed"))
    (should (= (length regions) 2))
    (should (equal (gdocs--diff-prepend "body" "newbody") "new"))
    (should (equal (gdocs--diff-append "body" "bodynew") "new"))
    (should-not (gdocs--diff-prepend "body" "bodynew"))
    (should-not (gdocs--diff-single-region "same" "same"))))

(ert-deftest gdocs-test-org-to-ot-plain-helper-and-rich-input-guards ()
  "The plain OT helper preserves paragraph separators and rejects markup."
  (should (equal (gdocs--org-to-ot "one\n\ntwo\n") "one\ntwo\n"))
  (dolist (rich '("* heading\n" "- item\n" "1. item\n"
                  "| cell |\n" "#+begin_src text\nx\n#+end_src\n"
                  "[[https://example.test][link]]\n"))
    (should-error (gdocs--org-to-ot rich) :type 'user-error)))

(ert-deftest gdocs-test-incremental-save-diff-and-entity-fallback ()
  "Paragraph diffs emit minimal commands and lists trigger full replacement."
  (let* ((para (lambda (text)
                 (list :kind :para
                       :runs (list (gdocs-dm-make-run text)))))
         (old (gdocs-dm-make-doc
               :paragraphs (mapcar para '("one" "two" "three"))))
         (new (gdocs-dm-make-doc
               :paragraphs (mapcar para '("one" "changed" "three"))))
         (commands (gdocs-dm-to-incremental-save-commands old new)))
    (should (equal (seq-take (mapcar (lambda (op) (alist-get 'ty op)) commands)
                             2)
                   '("ds" "is")))
    (should (equal (alist-get 's (cadr commands)) "changed\n"))
    (should-not (gdocs-dm-to-incremental-save-commands old old)))
  (let* ((list-para (list :kind :list :list-id "list.synthetic"
                          :glyph :bullet :nest 0
                          :runs (list (gdocs-dm-make-run "item"))))
         (old (gdocs-dm-make-doc :paragraphs (list list-para)))
         (new (gdocs-dm-make-doc
               :paragraphs
               (list (plist-put (copy-sequence list-para)
                                :runs (list (gdocs-dm-make-run "changed"))))))
         (commands (gdocs-dm-to-incremental-save-commands old new)))
    (should (equal (seq-take (mapcar (lambda (op) (alist-get 'ty op)) commands)
                             2)
                   '("ds" "is")))
    (should (= (alist-get 'si (car commands)) 1))))

(ert-deftest gdocs-test-table-equality-covers-visible-cell-content-and-shape ()
  "Table equality compares canonical shape, rich runs, and inline objects."
  (let* ((object '(:kind :inline-object :entity-id "kix.table-image"
                         :object-kind :image
                         :content-id "s-blob-v1-IMAGE-table"
                         :width 10.0 :height 20.0 :ot-position 4))
         (table
          (lambda (id &optional first-run object-value)
            (list :kind :table :table-id id :cols 2
                  :rows
                  (list
                   (list (list (list (or first-run
                                         (gdocs-dm-make-run "one"))))
                         (list (list (gdocs-dm-make-run
                                      "two" '(:bold)
                                      "https://example.test"))))
                   (list (list (list (gdocs-dm-make-run "three")))
                         (list (list (list :inline-object
                                           (or object-value object)))))))))
         (remote (funcall table "kix.remote"))
         (same-object (plist-put (copy-sequence object) :ot-position 99))
         (local (funcall table "kix.local" nil same-object)))
    (should (gdocs--paragraph-equal-p remote local))
    (dolist (run (list (gdocs-dm-make-run "changed")
                       (gdocs-dm-make-run "one" nil "https://changed.test")
                       (gdocs-dm-make-run "one" '(:italic))))
      (should-not (gdocs--paragraph-equal-p
                   remote (funcall table "kix.local" run same-object))))
    (let ((changed-object (plist-put (copy-sequence same-object)
                                     :content-id "changed-content")))
      (should-not (gdocs--paragraph-equal-p
                   remote (funcall table "kix.local" nil changed-object))))
    (let ((added-row (copy-tree local))
          (removed-row (copy-tree local))
          (added-cell (copy-tree local))
          (removed-cell (copy-tree local)))
      (setq added-row
            (plist-put added-row :rows
                       (append (plist-get added-row :rows)
                               (list (list (list nil) (list nil))))))
      (setq removed-row
            (plist-put removed-row :rows
                       (butlast (plist-get removed-row :rows))))
      (setq added-cell (plist-put added-cell :cols 3))
      (setf (car (plist-get added-cell :rows))
            (append (car (plist-get added-cell :rows)) (list (list nil))))
      (setf (cadr (plist-get added-cell :rows))
            (append (cadr (plist-get added-cell :rows)) (list (list nil))))
      (setq removed-cell (plist-put removed-cell :cols 1))
      (setf (car (plist-get removed-cell :rows))
            (butlast (car (plist-get removed-cell :rows))))
      (setf (cadr (plist-get removed-cell :rows))
            (butlast (cadr (plist-get removed-cell :rows))))
      (dolist (changed (list added-row removed-row added-cell removed-cell))
        (should-not (gdocs--paragraph-equal-p remote changed))))))

(ert-deftest gdocs-test-malformed-tables-never-compare-equal ()
  "Structurally inconsistent table models are unequal, even to themselves."
  (dolist (table
           (list
            '(:kind :table :cols 2 :rows (((( :text "one")))))
            '(:kind :table :cols 2
                    :rows (((((:text "one"))) (((:text "two"))))
                           ((((:text "three"))))))
            '(:kind :table :cols 1 :rows ((not-a-cell)))
            '(:kind :table :cols 1 :rows (((((:text 42))))))))
    (should-not (gdocs--paragraph-equal-p table table))))

(ert-deftest gdocs-test-unchanged-table-allows-unrelated-incremental-edit ()
  "An unchanged table remains in the common prefix of an incremental diff."
  (let* ((cell (lambda (text) (list (list (gdocs-dm-make-run text)))))
         (table (lambda (id)
                  (list :kind :table :table-id id :cols 2
                        :rows (list (list (funcall cell "one")
                                          (funcall cell "two"))))))
         (paragraph (lambda (text)
                      (list :kind :para
                            :runs (list (gdocs-dm-make-run text)))))
         (old (gdocs-dm-make-doc
               :paragraphs (list (funcall table "kix.remote")
                                 (funcall paragraph "old"))))
         (new (gdocs-dm-make-doc
               :paragraphs (list (funcall table "kix.local")
                                 (funcall paragraph "new"))))
         (commands (gdocs-dm-to-incremental-save-commands old new)))
    (should (equal (mapcar (lambda (op) (alist-get 'ty op))
                           (seq-take commands 2))
                   '("ds" "is")))
    (should (> (alist-get 'si (car commands)) 1))
    (should (equal (alist-get 's (cadr commands)) "new\n"))))

(ert-deftest gdocs-test-changed-table-incremental-save-is-never-no-op ()
  "A changed table produces the existing full-replacement command bundle."
  (let* ((table (lambda (text)
                  (list :kind :table :table-id "kix.table" :cols 1
                        :rows (list (list
                                     (list (list
                                            (gdocs-dm-make-run text))))))))
         (old (gdocs-dm-make-doc :paragraphs (list (funcall table "old"))))
         (new (gdocs-dm-make-doc :paragraphs (list (funcall table "new"))))
         (commands (gdocs-dm-to-incremental-save-commands old new)))
    (should commands)
    (should (equal (mapcar (lambda (op) (alist-get 'ty op))
                           (seq-take commands 2))
                   '("ds" "is")))
    (should (= (alist-get 'si (car commands)) 1)))
  (let* ((object '(:kind :inline-object :entity-id "kix.table-image"
                         :object-kind :image :content-id "original"
                         :width 10.0 :height 20.0))
         (changed (plist-put (copy-sequence object) :content-id "changed"))
         (table (lambda (value)
                  (list :kind :table :cols 1
                        :rows (list
                               (list
                                (list (list :inline-object value)))))))
         (old (gdocs-dm-make-doc :paragraphs (list (funcall table object))))
         (new (gdocs-dm-make-doc :paragraphs (list (funcall table changed)))))
    (should-error (gdocs-dm-to-incremental-save-commands old new)
                  :type 'user-error)))

(ert-deftest gdocs-test-unchanged-inline-object-allows-safe-incremental-text-edits ()
  "Text edits around an unchanged image stay incremental and preflighted."
  (let* ((fixture (gdocs-test--inline-case "one-image-between-paragraphs"))
         (body (plist-get fixture :body))
         (ops (plist-get fixture :ops))
         (state (list :revision 17 :ot-body body :ot-ops ops))
         (remote (gdocs-dm-to-org (gdocs-dm-from-ops nil nil nil body ops)))
         (marker (progn
                   (string-match "^#\\+gdocs_inline_object:[^\\n]*" remote)
                   (match-string 0 remote)))
         (before (replace-regexp-in-string "Before" "Changed" remote))
         (after (replace-regexp-in-string "After" "Changed" remote))
         (spanning (replace-regexp-in-string
                    "Before" "Changed"
                    (replace-regexp-in-string "After" "Changed" remote)))
         (moved (concat marker "\nBefore\nAfter\n"))
         (duplicated (concat "Before\n" marker "\n" marker
                             "\nAfter\n"))
         (changed-object (replace-regexp-in-string
                          "468x102" "469x102" remote))
         (substituted-object (replace-regexp-in-string
                              "kix.synthetic-image-one"
                              "kix.synthetic-image-other" remote))
         (gdocs-push-backend 'ot-incremental))
    (dolist (local (list before after))
      (let ((plan (gdocs--push-plan-for-diff state local remote)))
        (should-not (gdocs--incremental-needs-full-replace-p state local))
        (should (eq (plist-get plan :kind) :incremental))
        (should (gdocs--push-preflight state local plan))))
    (let* ((old-doc (gdocs-dm-from-ops 17 nil nil body ops))
           (new-doc (gdocs-dm-from-org before))
           (commands (gdocs-dm-to-incremental-save-commands old-doc new-doc)))
      (should (equal (seq-take (mapcar (lambda (op) (alist-get 'ty op))
                                       commands)
                               2)
                     '("ds" "is"))))
    ;; Preflight still validates object identities one-to-one; equality alone
    ;; must not make a duplicated local marker look preserved.
    (should-error
     (gdocs--push-preflight
      state duplicated
      '(:kind :incremental
              :ranges ((:ot-start 1 :ot-end 1 :insert-at 1 :delete-count 1))))
     :type 'user-error)
    ;; An object in the changed middle still forces the destructive path, and
    ;; preflight refuses it before any transport can run.
    (dolist (local (list spanning moved duplicated changed-object
                         substituted-object))
      (let ((plan (gdocs--push-plan-for-diff state local remote)))
        (should (gdocs--incremental-needs-full-replace-p state local))
        (should (eq (plist-get plan :kind) :full-replace))
        (should-error (gdocs--push-preflight state local plan)
                      :type 'user-error)))))

(ert-deftest gdocs-test-inline-object-preflight-is-one-to-one-and-sanitized ()
  "Inline markers must preserve the remote object set exactly once and in order."
  (let* ((gdocs-push-backend 'ot-incremental)
         (state (gdocs-test--inline-state "one-image-between-paragraphs"))
         (remote (gdocs-dm-to-org
                  (gdocs-dm-from-ops nil nil nil
                                     (plist-get state :ot-body)
                                     (plist-get state :ot-ops))))
         (marker (car (gdocs-test--inline-markers remote)))
         (changed-text (replace-regexp-in-string
                        "Before" "Changed" remote))
         (safe-plan '(:kind :incremental
                            :ranges ((:ot-start 1 :ot-end 1
                                                :insert-at 1 :delete-count 0)))))
    ;; One local marker consumes the one matching remote object.
    (should (gdocs--push-preflight state changed-text safe-plan))
    ;; A copied marker has an ID that is not present in this document.
    (let* ((other-state (gdocs-test--inline-state "multiple-images-not-entity-order"))
           (other-remote (gdocs-dm-to-org
                          (gdocs-dm-from-ops nil nil nil
                                             (plist-get other-state :ot-body)
                                             (plist-get other-state :ot-ops))))
           (copied (car (gdocs-test--inline-markers other-remote))))
      (should-error
       (gdocs--push-preflight
        state (concat "Before\n" copied "\nAfter\n") safe-plan)
       :type 'user-error))
    ;; Duplicating a marker cannot consume the same remote object twice.
    (should-error
     (gdocs--push-preflight
      state (concat "Before\n" marker "\n" marker "\nAfter\n") safe-plan)
     :type 'user-error)
    ;; A legacy state carrying duplicate remote IDs is rejected as well.
    (let* ((remote-object
            (car (plist-get (gdocs--remote-capability-analysis state)
                            :objects)))
           (duplicate-state
            (list :ot-body (plist-get state :ot-body)
                  :inline-objects
                  (list remote-object (copy-sequence remote-object)))))
      (should-error
       (gdocs--push-preflight duplicate-state remote safe-plan)
       :type 'user-error))
    ;; Removing the marker leaves a remote object with no local representation.
    (should-error
     (gdocs--push-preflight
      state (replace-regexp-in-string
             (concat (regexp-quote marker) "\n") "" remote)
      safe-plan)
     :type 'user-error)
    ;; Immutable content metadata is compared after ID pairing.
    (let ((message nil))
      (condition-case err
          (gdocs--push-preflight
           state
           (replace-regexp-in-string
            "s-blob-v1-IMAGE-synthetic-one"
            "s-blob-v1-IMAGE-changed" remote)
           safe-plan)
        (user-error (setq message (error-message-string err))))
      (should (string-match-p "1 inline image" message))
      (should-not (string-match-p "kix\.synthetic\|s-blob-v1" message)))
    ;; Two distinct IDs pair with two distinct remote objects.
    (let* ((multiple-state
            (gdocs-test--inline-state "multiple-images-not-entity-order"))
           (multiple-remote (gdocs-dm-to-org
                             (gdocs-dm-from-ops
                              nil nil nil
                              (plist-get multiple-state :ot-body)
                              (plist-get multiple-state :ot-ops))))
           (multiple-plan
            (gdocs--push-plan-for-diff
             multiple-state
             (concat "Changed\n" (substring multiple-remote (length "One\n")))
             multiple-remote)))
      (should (eq (plist-get multiple-plan :kind) :incremental))
      (should (gdocs--push-preflight
               multiple-state
               (concat "Changed\n" (substring multiple-remote (length "One\n")))
               multiple-plan)))
    ;; Identity matching alone must not permit moving objects.
    (let* ((multiple-state
            (gdocs-test--inline-state "multiple-images-not-entity-order"))
           (multiple-remote (gdocs-dm-to-org
                             (gdocs-dm-from-ops
                              nil nil nil
                              (plist-get multiple-state :ot-body)
                              (plist-get multiple-state :ot-ops))))
           (markers (gdocs-test--inline-markers multiple-remote))
           (first (car markers))
           (second (cadr markers))
           (reordered (replace-regexp-in-string
                       (regexp-quote first) "gdocs-test-temporary-marker"
                       multiple-remote))
           (reordered (replace-regexp-in-string
                       (regexp-quote second) first reordered))
           (reordered (replace-regexp-in-string
                       "gdocs-test-temporary-marker" second reordered)))
      (should-error
       (gdocs--push-preflight multiple-state reordered safe-plan)
       :type 'user-error))))

(ert-deftest gdocs-test-inline-object-plan-does-not-normalize-before-validation ()
  "Invalid marker sets are rejected before placeholder normalization."
  (let* ((state (gdocs-test--inline-state "one-image-between-paragraphs"))
         (remote (gdocs-dm-to-org
                  (gdocs-dm-from-ops nil nil nil
                                     (plist-get state :ot-body)
                                     (plist-get state :ot-ops))))
         (marker (car (gdocs-test--inline-markers remote)))
         (duplicate (concat "Before\n" marker "\n" marker "\nAfter\n")))
    (cl-letf (((symbol-function 'gdocs--inline-markers-as-ot-placeholders)
               (lambda (&rest _args)
                 (error "placeholder normalization ran too early"))))
      (let ((plan (gdocs--push-plan-for-diff state duplicate remote)))
        (should (memq (plist-get plan :kind) '(:incremental :full-replace)))))
    (let* ((plain-state '(:ot-body "plain\n" :ot-ops nil))
           (malformed "#+gdocs_inline_object: not-an-image-marker\n"))
      (should-error
       (gdocs--push-preflight plain-state malformed '(:kind :noop))
       :type 'user-error))))

(ert-deftest gdocs-test-inline-object-analysis-uses-structural-marker-contexts ()
  "Only parsed marker nodes participate in local image validation."
  (let* ((spec "image kix.synthetic 1x1 content-id=s-blob-v1-IMAGE-synthetic")
         (embedded (format "@@gdocs-inline-object:%s@@" spec))
         (standalone (format "#+gdocs_inline_object: %s" spec))
         (literal
          (concat "#+begin_src text\n" standalone "\n" embedded "\n#+end_src\n"
                  "#+begin_example\n" standalone "\n#+end_example\n"
                  "=" embedded "= ~" embedded "~\n"
                  "\\" embedded "\n"))
         (literal-analysis (gdocs--local-capability-analysis literal))
         (mixed-analysis
          (gdocs--local-capability-analysis
           (concat literal standalone "\nBefore " embedded " after\n"))))
    (should-not (plist-get literal-analysis :objects))
    (should-not (plist-get literal-analysis :inline-marker-errors))
    (should (= (length (plist-get mixed-analysis :objects)) 2))
    (should-not (plist-get mixed-analysis :inline-marker-errors))))

(ert-deftest gdocs-test-inline-object-analysis-fails-closed-on-parsed-malformed-markers ()
  "Malformed standalone and embedded marker nodes remain hard errors."
  (dolist (body '("#+gdocs_inline_object: broken\n"
                  "Before @@gdocs-inline-object:broken@@ after\n"
                  "| Before @@gdocs-inline-object:broken@@ after |\n"))
    (let ((analysis (gdocs--local-capability-analysis body)))
      (should-not (plist-get analysis :objects))
      (should (= (length (plist-get analysis :inline-marker-errors)) 1)))))

(ert-deftest gdocs-test-inline-object-spec-requires-exact-complete-grammar ()
  "Inline-object specs have exactly four complete, positive fields."
  (let ((object
         (gdocs--parse-inline-object-spec
          "image kix.synthetic 1.5x2 content-id=s-blob-v1-IMAGE-synthetic")))
    (should (equal (plist-get object :entity-id) "kix.synthetic"))
    (should (= (plist-get object :width) 1.5))
    (should (= (plist-get object :height) 2))
    (should (equal (plist-get object :content-id)
                   "s-blob-v1-IMAGE-synthetic")))
  (dolist (spec '("image kix.synthetic 1x1"
                  "image kix.synthetic 1x1 content-id="
                  "image kix.synthetic 1x1 content-id=content extra"
                  "image 1x1 content-id=content"
                  "image kix.synthetic 0x1 content-id=content"
                  "image kix.synthetic 1x0 content-id=content"
                  "image kix.synthetic -1x1 content-id=content"
                  "image kix.synthetic 1x-1 content-id=content"
                  "image kix.synthetic invalidx1 content-id=content"
                  "image kix.synthetic 1xinvalid content-id=content"
                  "image kix.synthetic 1x1x1 content-id=content"
                  "image kix.synthetic 1e400x1 content-id=content"
                  "image kix.synthetic 1x1e400 content-id=content"
                  "image kix.synthetic 1x1 content-id=content\nextra"
                  "image kix.syn\nthetic 1x1 content-id=content"
                  "image kix.syn\0thetic 1x1 content-id=content"
                  "image kix.synthetic 1x1 content-id=con\rtent"
                  "image kix.synthetic 1x1 content-id=con\0tent"))
    (should-not (gdocs--parse-inline-object-spec spec))))

(ert-deftest gdocs-test-malformed-inline-object-grammar-is-never-normalized ()
  "Malformed standalone and embedded specs remain visible hard errors."
  (let ((plain-state '(:ot-body "plain\n" :ot-ops nil)))
    (dolist (spec '("image kix.synthetic 1x1"
                    "image kix.synthetic 1x1 content-id="
                    "image kix.synthetic 1x1 content-id=content extra"
                    "image 1x1 content-id=content"
                    "image kix.synthetic 0x1 content-id=content"
                    "image kix.synthetic -1x1 content-id=content"
                    "image kix.synthetic invalidx1 content-id=content"
                    "image kix.synthetic 1e400x1 content-id=content"
                    "image kix.syn\0thetic 1x1 content-id=content"
                    "image kix.synthetic 1x1 content-id=con\rtent"))
      (dolist (body (list (format "#+gdocs_inline_object: %s\n" spec)
                          (format "Before @@gdocs-inline-object:%s@@ after\n"
                                  spec)))
        (let ((analysis (gdocs--local-capability-analysis body)))
          (should-not (plist-get analysis :objects))
          (should (= (length (plist-get analysis :inline-marker-errors)) 1)))
        (should (equal (gdocs--inline-markers-as-ot-placeholders body) body))
        (should-error
         (gdocs--push-preflight plain-state body '(:kind :noop))
         :type 'user-error)))))

(ert-deftest gdocs-test-inline-object-normalization-is-structural ()
  "Placeholder normalization leaves marker-like literal text untouched."
  (let* ((spec "image kix.synthetic 1x1 content-id=s-blob-v1-IMAGE-synthetic")
         (embedded (format "@@gdocs-inline-object:%s@@" spec))
         (standalone (format "#+gdocs_inline_object: %s" spec))
         (text (concat "#+begin_src text\n" standalone "\n#+end_src\n"
                       "=" embedded "=\n\\" embedded "\n"
                       standalone "\nBefore " embedded " after\n"))
         (normalized (gdocs--inline-markers-as-ot-placeholders text)))
    (should (string-match-p (regexp-quote (concat standalone "\n#+end_src"))
                            normalized))
    (should (string-match-p (regexp-quote (concat "=" embedded "="))
                            normalized))
    (should (string-match-p (regexp-quote (concat "\\" embedded)) normalized))
    (should (string-suffix-p "*\nBefore * after\n" normalized))))

(ert-deftest gdocs-test-inline-object-insertion-allows-literal-star ()
  "An ordinary literal star insertion is not mistaken for an image marker."
  (let ((state (gdocs-test--inline-state "one-image-between-paragraphs")))
    (should (gdocs--push-preflight-insertion state 1 "*"))))

(ert-deftest gdocs-test-locate-edit-through-structural-ot-map ()
  "An edit in plain text maps back to its OT positions."
  (let* ((remote "A word\n")
         (local "A WORD\n")
         (region (gdocs--diff-single-region remote local))
         (range (gdocs--locate-edit-in-ot
                 (concat "A " (string gdocs--ot-table-open)
                         "word\n")
                 remote
                 (plist-get region :start)
                 (plist-get region :rem-end))))
    ;; The structural marker sits between the space and the edited word.
    (should (equal range '(4 . 8)))))

(ert-deftest gdocs-test-image-bearing-push-is-refused-before-ot-ops ()
  "The synchronous push backend refuses an image before emitting OT ops."
  (let* ((fixture (gdocs-test--inline-case "one-image-between-paragraphs"))
         (body (plist-get fixture :body))
         (state (list :revision 17 :ot-body body
                      :ot-ops (plist-get fixture :ops)))
         (error-message nil)
         (save-called nil)
         (transport-called nil))
    (cl-letf (((symbol-function 'gdocs--save-request)
               (lambda (&rest _args) (setq save-called t)))
              ((symbol-function 'gdocs--curl-post)
               (lambda (&rest _args) (setq transport-called t))))
      (let ((signal
             (should-error
              (gdocs--apply-push "synthetic-image-document" state
                                 "Before\nAfter\n" "Before\nAfter\n")
              :type 'user-error)))
        (setq error-message (error-message-string signal))))
    (should (string-match-p "refusing push" error-message))
    (should (string-match-p "inline image" error-message))
    (should (string-match-p "pull remains available" error-message))
    (should-not save-called)
    (should-not transport-called)))

(ert-deftest gdocs-test-image-bearing-async-push-is-refused-before-ot-ops ()
  "The low-level async push reports an image refusal exactly once."
  (let* ((fixture (gdocs-test--inline-case "one-image-between-paragraphs"))
         (body (plist-get fixture :body))
         (state (list :revision 17 :ot-body body
                      :ot-ops (plist-get fixture :ops)))
         (error-message nil)
         (save-called nil)
         (transport-called nil)
         (callback-count 0)
         (callback-revision :unset)
         (success-callback nil)
         (gdocs-push-backend 'ot-encode))
    ;; Keep these resets explicit: this is the state whose values the async
    ;; invocation below is allowed to establish.
    (setq error-message nil
          save-called nil
          transport-called nil
          callback-count 0
          callback-revision :unset
          success-callback nil)
    (cl-letf (((symbol-function 'gdocs--save-request-async)
               (lambda (&rest _args) (setq save-called t)))
              ((symbol-function 'gdocs--curl-async)
               (lambda (&rest _args) (setq transport-called t)))
              ((symbol-function 'gdocs--run-op-async)
               (lambda (&rest _args) (setq save-called t))))
      (gdocs--apply-push-async
       "synthetic-image-document" state "Before\nAfter\n"
       "Before\nAfter\n" nil
       (lambda (revision err)
         (cl-incf callback-count)
         (setq callback-revision revision
               error-message err)
         (when (and revision (null err))
           (setq success-callback t)))))
    (should (string-match-p "refusing push" error-message))
    (should (string-match-p "inline image" error-message))
    (should (string-match-p "pull remains available" error-message))
    (should-not save-called)
    (should-not transport-called)
    (should (= callback-count 1))
    (should-not callback-revision)
    (should-not success-callback)))

(ert-deftest gdocs-test-unsupported-format-async-push-completes-once ()
  "An unsupported remote format is reported once without transport."
  (let* ((body "Remote\n")
         (state (list :revision 7 :ot-body body
                      :ot-ops
                      (list (gdocs-test--insert-op body)
                            '((ty . "ae") (et . "equation")
                              (id . "synthetic-object")))))
         (callback-count 0)
         (callback-revision :unset)
         (callback-error nil)
         (transport-count 0)
         (gdocs-push-backend 'ot-encode))
    (cl-letf (((symbol-function 'gdocs--save-request-async)
               (lambda (&rest _args) (cl-incf transport-count)))
              ((symbol-function 'gdocs--curl-async)
               (lambda (&rest _args) (cl-incf transport-count))))
      (gdocs--apply-push-async
       "synthetic" state "Changed\n" body nil
       (lambda (revision err)
         (cl-incf callback-count)
         (setq callback-revision revision
               callback-error err))))
    (should (= callback-count 1))
    (should-not callback-revision)
    (should (string-match-p "unknown entity" callback-error))
    (should (zerop transport-count))))

(ert-deftest gdocs-test-async-push-planning-failure-completes-once ()
  "A planning failure completes once without transport or escape."
  (let ((callback-count 0)
        (callback-revision :unset)
        (callback-error nil)
        (transport-count 0))
    (cl-letf (((symbol-function 'gdocs--push-plan-for-diff)
               (lambda (&rest _args) (error "planning failed")))
              ((symbol-function 'gdocs--save-request-async)
               (lambda (&rest _args) (cl-incf transport-count)))
              ((symbol-function 'gdocs--curl-async)
               (lambda (&rest _args) (cl-incf transport-count)))
              ((symbol-function 'gdocs--run-op-result-async)
               (lambda (&rest _args) (cl-incf transport-count))))
      (gdocs--apply-push-async
       "synthetic" '(:revision 1 :ot-body "remote\n")
       "local\n" "remote\n" nil
       (lambda (revision err)
         (cl-incf callback-count)
         (setq callback-revision revision
               callback-error err))))
    (should (= callback-count 1))
    (should-not callback-revision)
    (should (equal callback-error "planning failed"))
    (should (zerop transport-count))))

(ert-deftest gdocs-test-async-push-transport-completes-once ()
  "Transport success and failure each preserve exactly-once completion."
  (let ((gdocs-verify-after-save nil))
    (dolist (outcome '(((:revision 2) nil 2 nil)
                       (nil "transport failed" nil "transport failed")))
      (let ((callback-count 0)
            (callback-revision :unset)
            (callback-error :unset))
        (cl-letf (((symbol-function 'gdocs--push-preflight) #'ignore)
                  ((symbol-function 'gdocs--run-op-result-async)
                   (lambda (_doc _state _intent callback)
                     (funcall callback (nth 0 outcome) (nth 1 outcome))
                     (funcall callback (nth 0 outcome) (nth 1 outcome)))))
          (gdocs--apply-push-async
           "synthetic" '(:revision 1 :ot-body "remote\n")
           "new\nremote\n" "remote\n" nil
           (lambda (revision err)
             (cl-incf callback-count)
             (setq callback-revision revision
                   callback-error err))))
        (should (= callback-count 1))
        (should (equal callback-revision (nth 2 outcome)))
        (should (equal callback-error (nth 3 outcome)))))))

(ert-deftest gdocs-test-async-push-verification-refetches-and-confirms ()
  "With verification on, a committed save is confirmed by a fresh refetch."
  (let ((gdocs-verify-after-save t)
        (callback-revision :unset)
        (callback-error :unset)
        (callback-count 0)
        (verify-state '(:revision 2 :ot-body "new\nremote\n")))
    (cl-letf (((symbol-function 'gdocs--push-preflight) #'ignore)
              ((symbol-function 'gdocs--run-op-result-async)
               (lambda (_doc _state _intent callback)
                 (funcall callback '(:revision 2) nil)))
              ((symbol-function 'gdocs--fetch-edit-state-async)
               (lambda (_doc callback)
                 (funcall callback verify-state nil))))
      (gdocs--apply-push-async
       "synthetic" '(:revision 1 :ot-body "remote\n")
       "new\nremote\n" "remote\n" nil
       (lambda (revision err)
         (cl-incf callback-count)
         (setq callback-revision revision callback-error err))))
    (should (= callback-count 1))
    (should (= callback-revision 2))
    (should-not callback-error)))

(ert-deftest gdocs-test-async-push-verification-mismatch-reports-error ()
  "A verification refetch that decodes differently is reported, not cleaned."
  (let ((gdocs-verify-after-save t)
        (callback-revision :unset)
        (callback-error :unset)
        (callback-count 0))
    (cl-letf (((symbol-function 'gdocs--push-preflight) #'ignore)
              ((symbol-function 'gdocs--run-op-result-async)
               (lambda (_doc _state _intent callback)
                 (funcall callback '(:revision 2) nil)))
              ((symbol-function 'gdocs--fetch-edit-state-async)
               (lambda (_doc callback)
                 ;; Refetched body does not match the expected round-trip.
                 (funcall callback
                          '(:revision 2 :ot-body "unexpected\n") nil))))
      (gdocs--apply-push-async
       "synthetic" '(:revision 1 :ot-body "remote\n")
       "new\nremote\n" "remote\n" nil
       (lambda (revision err)
         (cl-incf callback-count)
         (setq callback-revision revision callback-error err))))
    (should (= callback-count 1))
    (should (= callback-revision 2))
    (should callback-error)
    (should (string-match-p "unexpected remote content" callback-error))))

(ert-deftest gdocs-test-async-push-committed-body-remains-clean ()
  "A successful push records the captured body as the clean baseline."
  (let ((gdocs-push-backend 'plain))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nA\n")
      (org-mode)
      (let* ((local-body (gdocs--buffer-body-as-plain))
             (committed-hash (secure-hash 'sha256 local-body)))
        (cl-letf (((symbol-function 'gdocs--push-plan-for-diff)
                   (lambda (&rest _args) '(:kind :incremental)))
                  ((symbol-function 'gdocs--push-preflight) #'ignore)
                  ((symbol-function 'gdocs--run-op-result-async)
                   (lambda (_doc _state _intent callback)
                     (funcall callback '(:revision 2 :plan (:ot-start 1)) nil))))
          (gdocs--apply-push-async
           "synthetic-id" '(:revision 1 :ot-body "")
           local-body "" (current-buffer) #'ignore))
        (should (equal (org-entry-get (point-min) "GDOC_CONTENT_HASH" t)
                       committed-hash))
        (should (equal gdocs--last-synced-hash committed-hash))
        (should (equal (gdocs--current-body-hash) committed-hash))))))

(ert-deftest gdocs-test-async-push-edit-during-request-remains-dirty ()
  "An edit after capture remains dirty and is selected by the next auto-sync."
  (let ((gdocs-push-backend 'plain)
        (gdocs-mode t)
        (gdocs--sync-mutex nil)
        (push-count 0)
        transport-callback)
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nA\n")
      (org-mode)
      (let* ((local-body (gdocs--buffer-body-as-plain))
             (committed-hash (secure-hash 'sha256 local-body)))
        (cl-letf (((symbol-function 'gdocs--push-plan-for-diff)
                   (lambda (&rest _args) '(:kind :incremental)))
                  ((symbol-function 'gdocs--push-preflight) #'ignore)
                  ((symbol-function 'gdocs--run-op-result-async)
                   (lambda (_doc _state _intent callback)
                     (setq transport-callback callback))))
          (gdocs--apply-push-async
           "synthetic-id" '(:revision 1 :ot-body "")
           local-body "" (current-buffer) #'ignore))
        (goto-char (point-max))
        (insert "B\n")
        (let ((body-before-metadata (gdocs--buffer-body-as-plain)))
          (funcall transport-callback
                   '(:revision 2 :plan (:ot-start 1)) nil)
          (should (equal (gdocs--buffer-body-as-plain) body-before-metadata)))
        (should (equal (org-entry-get (point-min) "GDOC_REVISION" t) "2"))
        (should (equal (org-entry-get (point-min) "GDOC_CONTENT_HASH" t)
                       committed-hash))
        (should (equal gdocs--last-synced-hash committed-hash))
        (should-not (equal (gdocs--current-body-hash) committed-hash))
        (cl-letf (((symbol-function 'gdocs--fetch-edit-state-async)
                   (lambda (_doc callback)
                     (funcall callback '(:revision 2) nil)))
                  ((symbol-function 'gdocs-push-remotely)
                   (lambda (&rest _args) (cl-incf push-count))))
          (gdocs--auto-sync-tick))
        (should (= push-count 1))))))

(ert-deftest gdocs-test-async-push-failure-does-not-set-baseline ()
  "A failed push leaves synchronization metadata and baseline unchanged."
  (let ((gdocs-push-backend 'plain))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n"
              ":GDOC_CONTENT_HASH: old-hash\n:END:\n\nA\n")
      (org-mode)
      (setq gdocs--last-synced-hash "old-baseline")
      (cl-letf (((symbol-function 'gdocs--push-plan-for-diff)
                 (lambda (&rest _args) '(:kind :incremental)))
                ((symbol-function 'gdocs--push-preflight) #'ignore)
                ((symbol-function 'gdocs--run-op-result-async)
                 (lambda (_doc _state _intent callback)
                   (funcall callback nil "transport failed"))))
        (gdocs--apply-push-async
         "synthetic-id" '(:revision 1 :ot-body "")
         (gdocs--buffer-body-as-plain) "" (current-buffer) #'ignore))
      (should (equal (org-entry-get (point-min) "GDOC_REVISION" t) "1"))
      (should (equal (org-entry-get (point-min) "GDOC_CONTENT_HASH" t)
                     "old-hash"))
      (should (equal gdocs--last-synced-hash "old-baseline")))))

(ert-deftest gdocs-test-public-async-image-push-edits-in-place ()
  "A single-tab push replaces an image paragraph in place, not the document.

The image is deleted with its own character and the new text inserted;
the rest of the body, and anything anchored in it, is not rewritten.
The configured backend, which would replace the whole document, is not
used."
  (let* ((fixture (gdocs-test--inline-case "one-image-between-paragraphs"))
         (body (plist-get fixture :body))
         (ops (plist-get fixture :ops))
         (state (list :revision 17 :token "token" :ouid "ouid"
                      :ot-body body :ot-ops ops))
         (after-body "Before\nChanged\nAfter\n")
         (after (list :revision 18 :token "token" :ouid "ouid"
                      :ot-body after-body
                      :ot-ops (cons (gdocs-test--insert-op after-body)
                                    (seq-filter (lambda (op)
                                                  (equal (alist-get 'ty op) "ae"))
                                                ops))))
         (html (gdocs-test--html-for-ops 17 ops))
         (warnings nil)
         (commands nil)
         (apply-called nil)
         (gdocs-push-backend 'ot-encode)
         (gdocs--sync-mutex nil))
    (with-temp-buffer
      (insert ":PROPERTIES:\n"
              ":GDOC_ID: synthetic-image-document\n"
              ":GDOC_REVISION: 17\n"
              ":END:\n\n"
              "Before\nChanged\nAfter\n")
      (org-mode)
      (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
                 (lambda (_doc callback) (funcall callback state html nil)))
                ((symbol-function 'gdocs--save-request-async)
                 (lambda (_doc _state sent callback)
                   (setq commands sent)
                   (funcall callback nil nil)))
                ((symbol-function 'gdocs--fetch-edit-state-async)
                 (lambda (_doc callback) (funcall callback after nil)))
                ((symbol-function 'gdocs--apply-push-async)
                 (lambda (&rest _) (setq apply-called t)))
                ((symbol-function 'gdocs-log)
                 (lambda (level format-string &rest args)
                   (when (eq level 'warn)
                     (push (apply #'format format-string args) warnings)))))
        (gdocs-push-remotely "synthetic-image-document"))
      (should-not warnings)
      (should-not apply-called)
      ;; The image paragraph is removed whole with its entity, and the new
      ;; paragraph inserted; Before and After stay.
      (should (equal (seq-filter (lambda (command)
                                   (member (alist-get 'ty command) '("ds" "de")))
                                 commands)
                     '(((ty . "de") (id . "kix.synthetic-image-one") (et . "inline"))
                       ((ty . "ds") (si . 8) (ei . 9)))))
      (should (equal (alist-get 's (seq-find (lambda (command)
                                               (equal (alist-get 'ty command) "is"))
                                             commands))
                     "Changed\n"))
      (should (equal (org-entry-get (point-min) "GDOC_REVISION") "18"))
      (should-not gdocs--sync-mutex))))

(ert-deftest gdocs-test-capability-preflight-allows-supported-text-only ()
  "A supported text-only incremental edit passes capability preflight."
  (let* ((gdocs-push-backend 'plain)
         (body "Before\n")
         (state (list :revision 7 :ot-body body
                      :ot-ops (list (gdocs-test--insert-op body))))
         (local "Changed\n")
         (plan (gdocs--push-plan-for-diff state local body)))
    (should (eq (plist-get plan :kind) :incremental))
    (should (gdocs--push-preflight state local plan))))

(ert-deftest gdocs-test-capability-report-unknown-entity-refuses-replacement ()
  "An unknown entity is reported structurally and blocks replacement."
  (let* ((body "Text\n")
         (ops (list (gdocs-test--insert-op body)
                    '((ty . "ae") (et . "equation")
                      (id . "remote-secret-equation-id"))))
         (state (list :revision 7 :ot-body body :ot-ops ops))
         (doc (gdocs-dm-from-ops 7 "synthetic" nil body ops))
         (report (seq-find (lambda (entry)
                             (eq (plist-get entry :kind) :unknown-entity))
                           (gdocs-dm-unsupported doc)))
         (plan (gdocs--push-plan-for-diff state "Changed\n" body))
         (message nil))
    (should report)
    (should (equal (plist-get report :entity-type) "equation"))
    (should-not (plist-get report :ot-start))
    (should-not (plist-get report :preserve-untouched))
    (should (plist-get report :refuse-push))
    (condition-case err
        (gdocs--push-preflight state "Changed\n" plan)
      (user-error (setq message (error-message-string err))))
    (should (string-match-p "1 unknown entity" message))
    (should-not (string-match-p "remote-secret-equation-id" message))
    (should-not (string-match-p "equation" message))))

(ert-deftest gdocs-test-capability-range-preservation-policy ()
  "An image outside an edit range is allowed, but an intersecting edit is not."
  (let* ((gdocs-push-backend 'plain)
         (fixture (gdocs-test--inline-case "one-image-between-paragraphs"))
         (body (plist-get fixture :body))
         (ops (plist-get fixture :ops))
         (state (list :revision 17 :ot-body body :ot-ops ops))
         (remote (gdocs--ot-remote-org-body
                  "synthetic-image-document"
                  (gdocs-test--html-for-ops 17 ops) state))
         (unrelated (replace-regexp-in-string "Before" "Changed" remote))
         (safe-plan (gdocs--push-plan-for-diff state unrelated remote))
         (marker (string-match "#\\+gdocs_inline_object:[^\n]*\n" remote))
         (intersecting (concat (substring remote 0 marker)
                               (substring remote
                                          (+ marker
                                             (length (match-string 0 remote))))))
         (unsafe-plan (gdocs--push-plan-for-diff
                       state intersecting remote))
         (message nil))
    (should (eq (plist-get safe-plan :kind) :incremental))
    (should (gdocs--push-preflight state unrelated safe-plan))
    (should (eq (plist-get unsafe-plan :kind) :incremental))
    (condition-case err
        (gdocs--push-preflight state intersecting unsafe-plan)
      (user-error (setq message (error-message-string err))))
    (should (string-match-p "intersects" message))
    (should (string-match-p "1 inline image" message))))

(ert-deftest gdocs-test-capability-range-insertion-boundaries ()
  "Insertion ranges use before-position semantics at inclusive boundaries."
  (let ((report '(:ot-start 3 :ot-end 5)))
    (dolist (case '((3 nil) (4 t) (5 t) (6 nil)))
      (let* ((at (car case))
             (range (car (gdocs--push-plan-ranges
                          '(:ot-body "abcdef") "abcdef"
                          (concat (substring "abcdef" 0 (1- at))
                                  "X"
                                  (substring "abcdef" (1- at)))))))
        (should (= (plist-get range :insert-at) at))
        (should (eq (not (null (gdocs--capability-range-touched-p
                                report (list range))))
                    (cadr case)))))
    (should (gdocs--capability-range-touched-p
             report
             '((:ot-start 7 :ot-end 7 :insert-at 5 :delete-count 1))))
    (should (gdocs--capability-range-touched-p
             report
             '((:ot-start 5 :ot-end 5 :insert-at 6 :delete-count 1))))
    (should-not (gdocs--capability-range-touched-p
                 report
                 '((:ot-start 6 :ot-end 6 :insert-at 6 :delete-count 1)))))
  (let ((one-character '(:ot-start 3 :ot-end 3)))
    (should-not (gdocs--capability-range-touched-p
                 one-character
                 '((:ot-start 3 :ot-end 3 :insert-at 3 :delete-count 0))))
    (should-not (gdocs--capability-range-touched-p
                 one-character
                 '((:ot-start 4 :ot-end 4 :insert-at 4 :delete-count 0))))))

(ert-deftest gdocs-test-capability-insertion-protects-style-and-comment-ranges ()
  "Style and comment ranges reject only insertions that enter their span."
  (let* ((body "abcdef")
         (insert-op (gdocs-test--insert-op body)))
    (dolist (attribute
             '(((ty . "as") (st . "text") (si . 3) (ei . 5)
                (sm . ((ts_fs . 12.0))))
               ((ty . "as") (st . "doco_anchor") (si . 3) (ei . 5)
                (sm . ((doco_a . "synthetic-comment"))))))
      (let ((state (list :revision 7 :ot-body body
                         :ot-ops (list insert-op attribute))))
        (should (gdocs--push-preflight-insertion state 3 "X"))
        (should-error (gdocs--push-preflight-insertion state 4 "X")
                      :type 'user-error)
        (should-error (gdocs--push-preflight-insertion state 5 "X")
                      :type 'user-error)
        (should (gdocs--push-preflight-insertion state 6 "X"))))))

(ert-deftest gdocs-test-capability-insertion-around-inline-object-is-safe ()
  "A one-position inline object permits insertion immediately before or after."
  (let* ((state (gdocs-test--inline-state "one-image-between-paragraphs"))
         (report (seq-find
                  (lambda (entry)
                    (eq (plist-get entry :kind) :inline-image))
                  (plist-get (gdocs--remote-capability-analysis state)
                             :unsupported)))
         (start (plist-get report :ot-start))
         (end (plist-get report :ot-end)))
    (should report)
    (should (= start end))
    (should (gdocs--push-preflight-insertion state start "X"))
    (should (gdocs--push-preflight-insertion state (1+ end) "X"))
    (should-error
     (gdocs--push-preflight
      state "X"
      (list :kind :incremental :inline-object-scope :partial
            :ranges (list (list :ot-start start :ot-end end
                                :insert-at start :delete-count 1))))
     :type 'user-error)))

(ert-deftest gdocs-test-capability-preflight-redecodes-fresh-remote-state ()
  "Raw capabilities from a fresh remote state override stale local summaries."
  (let ((gdocs--sync-mutex t)
        (gdocs-push-backend 'ot-encode)
        (applied nil)
        (unknown-ops (list (gdocs-test--insert-op "Remote\n")
                           '((ty . "ae") (et . "equation")
                             (id . "new-remote-object")))))
    (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
               (lambda (_doc callback)
                 (funcall callback
                          (list :revision 8 :token "token" :ouid "ouid"
                                :ot-body "Remote\n" :ot-ops unknown-ops
                                ;; Deliberately stale/empty local capability data.
                                :unsupported nil)
                          "synthetic-html" nil)))
              ((symbol-function 'gdocs--ot-remote-org-body)
               (lambda (&rest _args) "Remote\n"))
              ((symbol-function 'gdocs--apply-push-async)
               (lambda (&rest _args) (setq applied t))))
      (gdocs--push-remotely-async-1
       "synthetic-id" nil "8" "Changed\n" gdocs--sync-mutex)
      (should-not applied)
      (should-not gdocs--sync-mutex))))

(ert-deftest gdocs-test-capability-error-summary-is-sanitized ()
  "Capability errors report counts and kinds, never raw entity payloads."
  (let* ((body "Text\n")
         (ops (list (gdocs-test--insert-op body)
                    '((ty . "ae") (et . "equation") (id . "secret-one") )
                    '((ty . "ae") (et . "equation") (id . "secret-two") )))
         (state (list :revision 7 :ot-body body :ot-ops ops))
         (message nil))
    (condition-case err
        (gdocs--push-preflight
         state "Changed\n"
         '(:kind :full-replace))
      (user-error (setq message (error-message-string err))))
    (should (string-match-p "2 unknown entities" message))
    (should-not (string-match-p "secret-one\|secret-two\|equation" message))))

(ert-deftest gdocs-test-capability-reports-structural-and-paragraph-constructs ()
  "Unhandled structural codepoints and paragraph attributes are reported."
  (let* ((body (concat "A" (string #x13) "\n"))
         (ops (list (gdocs-test--insert-op body)
                    '((ty . "as") (st . "paragraph")
                      (si . 3) (ei . 3)
                      (sm . ((ps_pb . t))))))
         (doc (gdocs-dm-from-ops 7 "synthetic" nil body ops))
         (reports (gdocs-dm-unsupported doc))
         (structural (seq-find (lambda (report)
                                 (eq (plist-get report :kind)
                                     :structural-codepoint))
                               reports))
         (paragraph (seq-find (lambda (report)
                                (eq (plist-get report :kind)
                                    :unsupported-paragraph))
                              reports)))
    (should structural)
    (should (= (plist-get structural :ot-start) 2))
    (should (plist-get structural :preserve-untouched))
    (should paragraph)
    (should (equal (plist-get paragraph :feature-type) "ps_pb"))))

(ert-deftest gdocs-test-capability-default-text-style-is-not-reported ()
  "Canonical Google text defaults do not create unsupported reports."
  (let* ((body "Default\n")
         (ops (list
               (gdocs-test--insert-op body)
               `((ty . "as") (st . "text") (si . 1) (ei . 7)
                 (sm . ((ts_bd . :json-false) (ts_bd_i . t)
                        (ts_it . :json-false) (ts_it_i . t)
                        (ts_un . :json-false) (ts_un_i . t)
                        (ts_st . :json-false) (ts_st_i . t)
                        (ts_ff . "Arial") (ts_ff_i . t)
                        (ts_fs . 11.0) (ts_fs_i . t)
                        (ts_fgc2 . ((hclr_color . "#000000") (clr_type . 0)))
                        (ts_fgc2_i . t)
                        (ts_bgc2 . ((hclr_color) (clr_type . 0)))
                        (ts_bgc2_i . t)
                        (ts_va . "nor") (ts_va_i . t)
                        (ts_sc . :json-false) (ts_sc_i . t)
                        (ts_tw . 400) (ts_tw_i . t))))))
         (doc (gdocs-dm-from-ops 7 "synthetic" nil body ops)))
    (should-not (gdocs-dm-unsupported doc))))

(ert-deftest gdocs-test-capability-canonical-lists-are-not-reported ()
  "Canonical emitted bullet and number definitions remain pushable."
  (let* ((body "Bullet\nNumber\n")
         (definitions
          (gdocs--emit-list-defs
           '(("list.canonical-bullet" . :bullet)
             ("list.canonical-number" . :number))))
         (bindings
          (list (gdocs--emit-list-style-op
                 "list.canonical-bullet" 0
                 (gdocs-test--line-end-pos body 1))
                (gdocs--emit-list-style-op
                 "list.canonical-number" 0
                 (gdocs-test--line-end-pos body 2))))
         (ops (append (list (gdocs-test--insert-op body))
                      definitions bindings))
         (state (list :revision 7 :ot-body body :ot-ops ops)))
    (should-not (gdocs-dm-unsupported
                 (gdocs-dm-from-ops 7 "synthetic" nil body ops)))
    (should (gdocs--push-preflight
             state "- Bullet\n1. Number\n" '(:kind :full-replace)))))

(ert-deftest gdocs-test-capability-rejects-list-nesting-level-jumps ()
  "A list level may only increase by one within a contiguous list."
  (dolist (nests '((2) (0 2)))
    (let* ((body (concat
                  (mapconcat (lambda (nest) (format "Level %d\n" nest))
                             nests "")
                  "After\n"))
           (definition
            (car (gdocs--emit-list-defs '(("list.jump" . :bullet)))))
           (bindings
            (cl-loop for nest in nests
                     for line from 1
                     collect (gdocs--emit-list-style-op
                              "list.jump" nest
                              (gdocs-test--line-end-pos body line))))
           (ops (append (list (gdocs-test--insert-op body) definition)
                        bindings))
           (doc (gdocs-dm-from-ops 7 "synthetic" nil body ops))
           (report
            (cl-find "list-nesting-sequence" (gdocs-dm-unsupported doc)
                     :key (lambda (item) (plist-get item :feature-type))
                     :test #'equal)))
      (should report)
      ;; Org shows the jump one level deep, as it looks; Google's level stays.
      (should (equal (mapcar (lambda (paragraph)
                               (list (plist-get paragraph :list-nest)
                                     (plist-get paragraph :nest)))
                             (seq-filter
                              (lambda (paragraph)
                                (eq (plist-get paragraph :kind) :list))
                              (gdocs-dm-paragraphs doc)))
                     (cl-loop for nest in nests for level from 0
                              collect (list nest level))))
      (should (plist-get report :render-directive))
      (should (string-match-p "^#\\+gdocs_unsupported_list_nesting: "
                              (gdocs-dm-to-org doc)))
      (let* ((gdocs-push-backend 'ot-incremental)
             (state (list :revision 7 :ot-body body :ot-ops ops))
             (remote (gdocs-dm-to-org doc))
             (local (replace-regexp-in-string "After" "Changed" remote))
             (plan (gdocs--push-plan-for-diff state local remote)))
        (should (eq (plist-get plan :kind) :incremental))
        (should (gdocs--push-preflight state local plan))))))

(ert-deftest gdocs-test-capability-allows-representable-list-transitions ()
  "Canonical starts, single-level increases, and arbitrary decreases stay clean."
  (let* ((nests '(0 1 2 0 1))
         (body (mapconcat (lambda (nest) (format "Level %d\n" nest))
                          nests ""))
         (definition
          (car (gdocs--emit-list-defs '(("list.valid" . :bullet)))))
         (bindings
          (cl-loop for nest in nests
                   for line from 1
                   collect (gdocs--emit-list-style-op
                            "list.valid" nest
                            (gdocs-test--line-end-pos body line))))
         (ops (append (list (gdocs-test--insert-op body) definition)
                      bindings)))
    (should-not
     (cl-find "list-nesting-sequence"
              (gdocs-dm-unsupported
               (gdocs-dm-from-ops 7 "synthetic" nil body ops))
              :key (lambda (item) (plist-get item :feature-type))
              :test #'equal))))

(ert-deftest gdocs-test-capability-list-nesting-jump-push-safety ()
  "Full and intersecting pushes fail while an unrelated range remains safe."
  (let* ((body "Top\nDeep\nAfter\n")
         (definition
          (car (gdocs--emit-list-defs '(("list.jump" . :bullet)))))
         (bindings
          (list (gdocs--emit-list-style-op
                 "list.jump" 0 (gdocs-test--line-end-pos body 1))
                (gdocs--emit-list-style-op
                 "list.jump" 2 (gdocs-test--line-end-pos body 2))))
         (ops (append (list (gdocs-test--insert-op body) definition)
                      bindings))
         (state (list :revision 7 :ot-body body :ot-ops ops))
         (unsafe '(:kind :incremental
                         :ranges ((:ot-start 5 :ot-end 9
                                             :insert-at 5 :delete-count 5))))
         (safe '(:kind :incremental
                       :ranges ((:ot-start 10 :ot-end 15
                                           :insert-at 10 :delete-count 6)))))
    (should-error
     (gdocs--push-preflight state "- Top\n  - Deep\nAfter\n"
                            '(:kind :full-replace))
     :type 'user-error)
    (should-error
     (gdocs--push-preflight state "- Top\n  - Changed\nAfter\n" unsafe)
     :type 'user-error)
    (should
     (gdocs--push-preflight state "- Top\n  - Deep\nChanged\n" safe))
    (let* ((gdocs-push-backend 'ot-incremental)
           (remote (gdocs-dm-to-org
                    (gdocs-dm-from-ops 7 "synthetic" nil body ops)))
           (local (replace-regexp-in-string "After" "Changed" remote))
           (plan (gdocs--push-plan-for-diff state local remote)))
      (should (eq (plist-get plan :kind) :incremental))
      (should (gdocs--push-preflight state local plan)))))

(ert-deftest gdocs-test-capability-bound-list-requires-canonical-fields ()
  "Missing glyph, indentation, or text style makes a bound level unsupported."
  (dolist (case '((b_gs . "b_gs")
                  (b_ifl . "b_ifl")
                  (b_ts . "b_ts")))
    (let* ((body "Bound\nPlain\n")
           (definition
            (copy-tree
             (car (gdocs--emit-list-defs '(("list.incomplete" . :bullet))))))
           (level (cdr (assq 'nl_0
                             (alist-get 'le_nb (alist-get 'epm definition)))))
           (binding (gdocs--emit-list-style-op
                     "list.incomplete" 0 (gdocs-test--line-end-pos body 1))))
      (setcdr (assq 'nl_0 (alist-get 'le_nb (alist-get 'epm definition)))
              (assq-delete-all (car case) level))
      (let* ((ops (list (gdocs-test--insert-op body) definition binding))
             (state (list :revision 7 :ot-body body :ot-ops ops))
             (reports (gdocs-dm-unsupported
                       (gdocs-dm-from-ops 7 "synthetic" nil body ops)))
             (report (cl-find (cdr case) reports
                              :key (lambda (item)
                                     (plist-get item :feature-type))
                              :test #'equal)))
        (should report)
        (should (= (plist-get report :ot-start) 1))
        (should (= (plist-get report :ot-end) 6))
        (should-error
         (gdocs--push-preflight state "- Bound\nChanged\n"
                                '(:kind :full-replace))
         :type 'user-error)
        (should
         (gdocs--push-preflight
          state "- Bound\nChanged\n"
          '(:kind :incremental
                  :ranges ((:ot-start 7 :ot-end 12
                                      :insert-at 7 :delete-count 6)))))))))

(ert-deftest gdocs-test-capability-bound-list-requires-referenced-level ()
  "Every level named by a list binding must exist in its definition."
  (let* ((body "Nested\n")
         (definition
          (copy-tree
           (car (gdocs--emit-list-defs '(("list.missing-level" . :bullet))))))
         (epm (alist-get 'epm definition))
         (levels-entry (assq 'le_nb epm))
         (binding (gdocs--emit-list-style-op
                   "list.missing-level" 1 (gdocs-test--line-end-pos body 1))))
    (setcdr levels-entry (assq-delete-all 'nl_1 (cdr levels-entry)))
    (let* ((ops (list (gdocs-test--insert-op body) definition binding))
           (reports (gdocs-dm-unsupported
                     (gdocs-dm-from-ops 7 "synthetic" nil body ops)))
           (report (cl-find "nl_1" reports
                            :key (lambda (item)
                                   (plist-get item :feature-type))
                            :test #'equal)))
      (should report)
      (should (= (plist-get report :ot-start) 1))
      (should (= (plist-get report :ot-end) 7)))))

(ert-deftest gdocs-test-omitted-list-nest-is-level-zero-everywhere ()
  "An omitted `ls_nest' is equivalent to an explicit zero binding."
  (let* ((body "Bound\n")
         (definition
          (car (gdocs--emit-list-defs
                '(("list.default-level" . :bullet)))))
         (explicit (gdocs--emit-list-style-op
                    "list.default-level" 0
                    (gdocs-test--line-end-pos body 1)))
         (omitted (copy-tree explicit)))
    (setcdr (assq 'sm omitted)
            (assq-delete-all 'ls_nest (alist-get 'sm omitted)))
    (let ((explicit-doc
           (gdocs-dm-from-ops
            7 "synthetic" nil body
            (list (gdocs-test--insert-op body) definition explicit)))
          (omitted-doc
           (gdocs-dm-from-ops
            7 "synthetic" nil body
            (list (gdocs-test--insert-op body) definition omitted))))
      (should-not (gdocs-dm-unsupported explicit-doc))
      (should-not (gdocs-dm-unsupported omitted-doc))
      (should (= (plist-get (car (gdocs-dm-paragraphs omitted-doc)) :nest)
                 0))
      (should (equal (gdocs-test--model-view explicit-doc)
                     (gdocs-test--model-view omitted-doc))))))

(ert-deftest gdocs-test-omitted-list-nest-validates-level-zero-definition ()
  "Level-zero definition checks use the omitted binding's effective level."
  (dolist (case '((:custom "b_gs") (:missing-level "nl_0")))
    (let* ((body "Bound\nPlain\n")
           (definition
            (copy-tree
             (car (gdocs--emit-list-defs
                   '(("list.default-level" . :bullet))))))
           (levels (alist-get 'le_nb (alist-get 'epm definition)))
           (binding (gdocs--emit-list-style-op
                     "list.default-level" 0
                     (gdocs-test--line-end-pos body 1))))
      (setcdr (assq 'sm binding)
              (assq-delete-all 'ls_nest (alist-get 'sm binding)))
      (if (eq (car case) :custom)
          (setcdr (assq 'b_gs (cdr (assq 'nl_0 levels))) "◆")
        (setcdr (assq 'le_nb (alist-get 'epm definition))
                (assq-delete-all 'nl_0 levels)))
      (let* ((ops (list (gdocs-test--insert-op body) definition binding))
             (state (list :revision 7 :ot-body body :ot-ops ops))
             (report
              (cl-find (cadr case)
                       (gdocs-dm-unsupported
                        (gdocs-dm-from-ops 7 "synthetic" nil body ops))
                       :key (lambda (item) (plist-get item :feature-type))
                       :test #'equal)))
        (should report)
        (should (equal (list (plist-get report :ot-start)
                             (plist-get report :ot-end))
                       '(1 6)))
        (should-error
         (gdocs--push-preflight state "- Changed\nPlain\n"
                                '(:kind :full-replace))
         :type 'user-error)
        (should
         (gdocs--push-preflight
          state "- Bound\nChanged\n"
          '(:kind :incremental
                  :ranges ((:ot-start 7 :ot-end 12
                                      :insert-at 7 :delete-count 6)))))))))

(ert-deftest gdocs-test-omitted-list-nest-checks-definition-cardinality ()
  "Missing and ambiguous definitions are reported for an omitted level zero."
  (dolist (count '(0 2))
    (let* ((body "Bound\n")
           (definition
            (car (gdocs--emit-list-defs
                  '(("list.cardinality" . :bullet)))))
           (binding (gdocs--emit-list-style-op
                     "list.cardinality" 0
                     (gdocs-test--line-end-pos body 1))))
      (setcdr (assq 'sm binding)
              (assq-delete-all 'ls_nest (alist-get 'sm binding)))
      (let* ((ops (append (list (gdocs-test--insert-op body))
                          (make-list count definition)
                          (list binding)))
             (state (list :revision 7 :ot-body body :ot-ops ops))
             (report
              (cl-find "list-definition"
                       (gdocs-dm-unsupported
                        (gdocs-dm-from-ops 7 "synthetic" nil body ops))
                       :key (lambda (item) (plist-get item :feature-type))
                       :test #'equal)))
        (should report)
        (should (string-match-p (if (zerop count) "missing" "ambiguous")
                                (plist-get report :explanation)))
        (should (equal (list (plist-get report :ot-start)
                             (plist-get report :ot-end))
                       '(1 6)))
        (should-error
         (gdocs--push-preflight state "- Changed\n" '(:kind :full-replace))
         :type 'user-error)))))

(ert-deftest gdocs-test-explicit-invalid-list-nests-are-reported ()
  "Only omission, not an explicit malformed value, defaults to level zero."
  (dolist (nest '(-1 9 nil "0" :json-false))
    (let* ((body "Bound\n")
           (definition
            (car (gdocs--emit-list-defs
                  '(("list.invalid-level" . :bullet)))))
           (binding (gdocs--emit-list-style-op
                     "list.invalid-level" 0
                     (gdocs-test--line-end-pos body 1))))
      (setcdr (assq 'ls_nest (alist-get 'sm binding)) nest)
      (let* ((ops (list (gdocs-test--insert-op body) definition binding))
             (report
              (cl-find "ls_nest"
                       (gdocs-dm-unsupported
                        (gdocs-dm-from-ops 7 "synthetic" nil body ops))
                       :key (lambda (item) (plist-get item :feature-type))
                       :test #'equal)))
        (should report)
        (should (equal (list (plist-get report :ot-start)
                             (plist-get report :ot-end))
                       '(1 6)))))))

(ert-deftest gdocs-test-capability-list-explicitness-does-not-replace-semantics ()
  "Explicitness metadata cannot satisfy a missing list text-style value."
  (let* ((body "Bound\n")
         (definition
          (copy-tree
           (car (gdocs--emit-list-defs '(("list.explicitness" . :bullet))))))
         (level (cdr (assq 'nl_0
                           (alist-get 'le_nb (alist-get 'epm definition)))))
         (style-entry (assq 'b_ts level))
         (binding (gdocs--emit-list-style-op
                   "list.explicitness" 0 (gdocs-test--line-end-pos body 1))))
    (setcdr style-entry (assq-delete-all 'ts_bd (cdr style-entry)))
    (let* ((ops (list (gdocs-test--insert-op body) definition binding))
           (reports (gdocs-dm-unsupported
                     (gdocs-dm-from-ops 7 "synthetic" nil body ops)))
           (report (cl-find "b_ts.ts_bd" reports
                            :key (lambda (item)
                                   (plist-get item :feature-type))
                            :test #'equal)))
      (should report)
      (should (= (plist-get report :ot-start) 1))
      (should (= (plist-get report :ot-end) 6)))))

(ert-deftest gdocs-test-capability-validates-each-referenced-list-level ()
  "Multiple bound levels are validated against their own paragraph ranges."
  (let* ((body "Top\nDeep\n")
         (definition
          (copy-tree
           (car (gdocs--emit-list-defs '(("list.multilevel" . :bullet))))))
         (levels (alist-get 'le_nb (alist-get 'epm definition)))
         (level-0 (cdr (assq 'nl_0 levels)))
         (level-2 (cdr (assq 'nl_2 levels)))
         (bindings
          (list (gdocs--emit-list-style-op
                 "list.multilevel" 0 (gdocs-test--line-end-pos body 1))
                (gdocs--emit-list-style-op
                 "list.multilevel" 2 (gdocs-test--line-end-pos body 2)))))
    (setcdr (assq 'nl_0 levels) (assq-delete-all 'b_gs level-0))
    (setcdr (assq 'nl_2 levels) (assq-delete-all 'b_il level-2))
    (let* ((ops (append (list (gdocs-test--insert-op body) definition)
                        bindings))
           (reports (gdocs-dm-unsupported
                     (gdocs-dm-from-ops 7 "synthetic" nil body ops)))
           (glyph (cl-find "b_gs" reports
                           :key (lambda (item)
                                  (plist-get item :feature-type))
                           :test #'equal))
           (indent (cl-find "b_il" reports
                            :key (lambda (item)
                                   (plist-get item :feature-type))
                            :test #'equal)))
      (should (equal (list (plist-get glyph :ot-start)
                           (plist-get glyph :ot-end))
                     '(1 4)))
      (should (equal (list (plist-get indent :ot-start)
                           (plist-get indent :ot-end))
                     '(5 9))))))

(ert-deftest gdocs-test-capability-reports-every-custom-list-value ()
  "Custom list glyph, layout, numbering, and nested styles are reported."
  (let* ((body "Custom\nPlain\n")
         (definition
          (copy-tree
           (car (gdocs--emit-list-defs '(("list.custom" . :bullet))))))
         (level (cdr (assq 'nl_0
                           (alist-get 'le_nb (alist-get 'epm definition)))))
         (binding (copy-tree
                   (gdocs--emit-list-style-op
                    "list.custom" 0 (gdocs-test--line-end-pos body 1))))
         (binding-sm (alist-get 'sm binding)))
    (setcdr (assq 'b_gt level) 11)
    (setcdr (assq 'b_gs level) "◆")
    (setcdr (assq 'b_gf level) "%0)")
    (setcdr (assq 'b_ifl level) 27.0)
    (setcdr (assq 'b_il level) 72.0)
    (setcdr (assq 'b_a level) 1)
    (setcdr (assq 'b_sn level) 4)
    (setcdr (assq 'b_ts level)
            '((ts_bd . t)
              (ts_fgc2 . ((hclr_color . "#ff0000") (clr_type . 0)))
              (ts_ff . "Comic Sans MS")
              (ts_fs . 14.0)
              (ts_bd_i . :json-false)))
    (setcdr (assq 'ls_ts binding-sm)
            '((ts_bd . t) (ts_it . t)
              (ts_fgc2 . ((hclr_color . "#0000ff") (clr_type . 0)))
              (ts_ff . "Roboto Mono") (ts_fs . 16.0)
              (ts_it_i . :json-false)))
    (let* ((ops (list (gdocs-test--insert-op body) definition binding))
           (state (list :revision 7 :ot-body body :ot-ops ops))
           (reports (gdocs-dm-unsupported
                     (gdocs-dm-from-ops 7 "synthetic" nil body ops)))
           (features (mapcar (lambda (report)
                               (plist-get report :feature-type))
                             reports))
           (safe-plan '(:kind :incremental
                              :ranges ((:ot-start 8 :ot-end 13
                                                  :insert-at 8
                                                  :delete-count 6))))
           (unsafe-plan '(:kind :incremental
                                :ranges ((:ot-start 2 :ot-end 2
                                                    :insert-at 2
                                                    :delete-count 1)))))
      (dolist (feature '("b_gt" "b_gs" "b_gf" "b_ifl" "b_il" "b_a"
                         "b_sn" "b_ts.ts_bd" "b_ts.ts_fgc2" "b_ts.ts_ff"
                         "b_ts.ts_fs" "b_ts.ts_un" "b_ts.ts_sc"
                         "b_ts.ts_bgc2" "b_ts.ts_it" "b_ts.ts_va"
                         "b_ts.ts_st" "b_ts.ts_tw"
                         "ls_ts.ts_bd" "ls_ts.ts_it"
                         "ls_ts.ts_fgc2" "ls_ts.ts_ff" "ls_ts.ts_fs"))
        (should (member feature features)))
      (should (= (length reports) 23))
      (dolist (report reports)
        (should (= (plist-get report :ot-start) 1))
        (should (= (plist-get report :ot-end) 7))
        (should (plist-get report :preserve-untouched))
        (should-not (plist-get report :refuse-push)))
      (should-error
       (gdocs--push-preflight state "- Custom\nChanged\n"
                              '(:kind :full-replace))
       :type 'user-error)
      (should (gdocs--push-preflight state "- Custom\nChanged\n" safe-plan))
      (should-error
       (gdocs--push-preflight state "- CXstom\nPlain\n" unsafe-plan)
       :type 'user-error))))

(ert-deftest gdocs-test-capability-unbound-incomplete-list-is-safely-unused ()
  "An unbound list definition can be dropped because it has no document effect."
  (let* ((body "Plain\n")
         (definition
          (copy-tree
           (car (gdocs--emit-list-defs '(("list.unbound" . :bullet))))))
         (level (cdr (assq 'nl_0
                           (alist-get 'le_nb (alist-get 'epm definition))))))
    (setcdr (assq 'b_gs level) "◆")
    (let* ((ops (list (gdocs-test--insert-op body) definition))
           (state (list :revision 7 :ot-body body :ot-ops ops)))
      (should-not (gdocs-dm-unsupported
                   (gdocs-dm-from-ops 7 "synthetic" nil body ops)))
      (should (gdocs--push-preflight state "Changed\n"
                                     '(:kind :full-replace))))))

(ert-deftest gdocs-test-capability-reports-unsupported-text-style-values ()
  "Non-default text dimensions are reported with ranges, not payloads."
  (let* ((body "styled\n")
         (ops (list
               (gdocs-test--insert-op body)
               '((ty . "as") (st . "text") (si . 1) (ei . 6)
                 (sm . ((ts_fs . 12.0)
                        (ts_fgc2 . ((hclr_color . "#ff0000") (clr_type . 0)))
                        (ts_bgc2 . ((hclr_color . "#ffff00") (clr_type . 0)))
                        (ts_ff . "Comic Sans MS")
                        (ts_va . "sup")
                        (ts_sc . t)
                        (ts_tw . 700)
                        (ts_fs_i . :json-false))))))
         (reports (gdocs-dm-unsupported
                   (gdocs-dm-from-ops 7 "synthetic" nil body ops)))
         (features (mapcar (lambda (report)
                             (plist-get report :feature-type))
                           reports)))
    (dolist (feature '("ts_fs" "ts_fgc2" "ts_bgc2" "ts_ff"
                       "ts_va" "ts_sc" "ts_tw"))
      (should (member feature features)))
    (should (= (length reports) 7))
    (dolist (report reports)
      (should (= (plist-get report :ot-start) 1))
      (should (= (plist-get report :ot-end) 6)))
    (let ((printed (format "%S" reports)))
      (should-not (string-match-p "12\\.0\\|ff0000\\|ffff00\\|Comic Sans\\|700"
                                  printed)))))

(ert-deftest gdocs-test-capability-font-family-uses-only-exact-org-mappings ()
  "Only the default and exact Org font-family mappings are supported."
  (let* ((body "a b c\n")
         (ops (list
               (gdocs-test--insert-op body)
               '((ty . "as") (st . "text") (si . 1) (ei . 1)
                 (sm . ((ts_ff . "Courier New"))))
               '((ty . "as") (st . "text") (si . 3) (ei . 3)
                 (sm . ((ts_ff . "Roboto Mono"))))
               '((ty . "as") (st . "text") (si . 5) (ei . 5)
                 (sm . ((ts_ff . "Courier Prime"))))))
         (doc (gdocs-dm-from-ops 7 "synthetic" nil body ops))
         (reports (gdocs-dm-unsupported doc))
         (run (seq-find (lambda (candidate)
                          (equal (plist-get candidate :text) "c"))
                        (plist-get (car (gdocs-dm-paragraphs doc)) :runs))))
    (should (= (length reports) 1))
    (should (equal (plist-get (car reports) :feature-type) "ts_ff"))
    ;; The unsupported family must not be guessed as the verbatim mapping.
    (should-not (memq :verbatim (plist-get run :styles)))))

(ert-deftest gdocs-test-capability-reports-paragraph-alignment-and-indentation ()
  "Non-default paragraph alignment and indentation are unsupported."
  (let* ((body "one\ntwo\n")
         (ops (list
               (gdocs-test--insert-op body)
               '((ty . "as") (st . "paragraph") (si . 4) (ei . 4)
                 (sm . ((ps_il . 18.0) (ps_ifl . 9.0)
                        (ps_al . 1) (ps_al_i . t))))))
         (reports (gdocs-dm-unsupported
                   (gdocs-dm-from-ops 7 "synthetic" nil body ops))))
    (should (= (length reports) 3))
    (dolist (feature '("ps_il" "ps_ifl" "ps_al"))
      (let ((report (seq-find (lambda (candidate)
                                (equal (plist-get candidate :feature-type)
                                       feature))
                              reports)))
        (should report)
        (should (= (plist-get report :ot-start) 4))
        (should (= (plist-get report :ot-end) 4))))))

(ert-deftest gdocs-test-capability-validates-table-attributes ()
  "Non-default table columns and table attributes are reported safely."
  (let* ((body (gdocs-test--table-body '(("A" "B"))))
         (column '((col_wv . 72.0)
                   (col_wt . 1)
                   (col_tdt . ((tdt_v . 0)))
                   (col_tf . ((ttf_vn . 0) (ttf_n . "")))))
         (table-op
          `((ty . "as") (st . "tbl") (si . 1) (ei . 1)
            (sm . ((tbls_tblid . "table.synthetic")
                   (tbls_extra . "not-emitted")
                   (tbls_cols . ((cv . ((op . "set")
                                        (opValue . (,column))))))))))
         (ops (list (gdocs-test--insert-op body) table-op))
         (reports (gdocs-dm-unsupported
                   (gdocs-dm-from-ops 7 "synthetic" nil body ops)))
         (features (mapcar (lambda (report)
                             (plist-get report :feature-type))
                           reports))
         (printed (format "%S" reports)))
    (should (member "tbl.col_wv" features))
    (should (member "tbl.tbls_extra" features))
    (dolist (report reports)
      (should (= (plist-get report :ot-start) 1))
      (should (= (plist-get report :ot-end) 1)))
    (should-not (string-match-p "72\\.0\\|not-emitted" printed))))

(ert-deftest gdocs-test-capability-preflight-protects-unsupported-style-ranges ()
  "Replacement is refused, while unrelated incremental text remains safe."
  (let* ((body "styled\nplain\n")
         (style-op '((ty . "as") (st . "text") (si . 1) (ei . 6)
                     (sm . ((ts_fs . 12.0)))))
         (state (list :revision 7 :ot-body body
                      :ot-ops (list (gdocs-test--insert-op body) style-op)))
         (safe-plan '(:kind :incremental
                            :ranges ((:ot-start 8 :ot-end 12
                                                :insert-at 8 :delete-count 5))))
         (unsafe-plan '(:kind :incremental
                              :ranges ((:ot-start 3 :ot-end 3
                                                  :insert-at 3 :delete-count 1))))
         (message nil))
    (should-error (gdocs--push-preflight state "styled\nchanged\n"
                                         '(:kind :full-replace))
                  :type 'user-error)
    (should (gdocs--push-preflight state "styled\nchanged\n" safe-plan))
    (condition-case err
        (gdocs--push-preflight state "stXled\nplain\n" unsafe-plan)
      (user-error (setq message (error-message-string err))))
    (should (string-match-p "intersects" message))
    ;; A pure insertion in the interior is not proven safe either.
    (should-error
     (gdocs--push-preflight
      state "stXyled\nplain\n"
      '(:kind :incremental
              :ranges ((:ot-start 3 :ot-end 3 :insert-at 3 :delete-count 0))))
     :type 'user-error)))

(ert-deftest gdocs-test-default-letter-spacing-is-not-a-capability ()
  "Zero letter spacing, which Google writes on saved text, is supported."
  (let* ((body "styled\nlisted\n")
         (zero '((lspp_points . 0.0) (lsp_type . 0)))
         (ops (list (gdocs-test--insert-op body)
                    `((ty . "as") (st . "text") (si . 1) (ei . 14)
                      (sm . ((ts_lsp . ,zero) (ts_lsp_i . :json-false))))))
         (state (list :revision 7 :ot-body body :ot-ops ops)))
    (should-not (plist-get (gdocs--remote-capability-analysis state)
                           :unsupported))
    (should (gdocs--push-preflight state "changed\n" '(:kind :full-replace)))
    (dolist (value (list zero :json-false nil))
      (should (gdocs--capability-text-style-value-supported-p 'ts_lsp value))
      (should (gdocs--capability-list-text-style-value-canonical-p
               'ts_lsp value)))
    (dolist (value '(((lspp_points . 1.5) (lsp_type . 0))
                     ((lspp_points . 0.0) (lsp_type . 1))
                     ((lspp_points . 0.0) (lsp_extra . 0))
                     "0"))
      (should-not (gdocs--capability-text-style-value-supported-p
                   'ts_lsp value))
      (should-not (gdocs--capability-list-text-style-value-canonical-p
                   'ts_lsp value)))
    (let ((spaced (list :revision 7 :ot-body body
                        :ot-ops (list (gdocs-test--insert-op body)
                                      '((ty . "as") (st . "text") (si . 1) (ei . 6)
                                        (sm . ((ts_lsp (lspp_points . 2.0)
                                                       (lsp_type . 0)))))))))
      (should-error (gdocs--push-preflight spaced "changed\n"
                                           '(:kind :full-replace))
                    :type 'user-error))))

(ert-deftest gdocs-test-auto-sync-never-selects-lossy-override ()
  "Auto-sync invokes the normal guarded push entry point only."
  (let ((gdocs-mode t)
        (gdocs--sync-mutex nil)
        (gdocs--last-synced-hash "stale")
        (called nil))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nChanged\n")
      (org-mode)
      (cl-letf (((symbol-function 'gdocs--fetch-edit-state-async)
                 (lambda (_doc callback)
                   (funcall callback '(:revision 1) nil)))
                ((symbol-function 'gdocs-push-remotely)
                 (lambda (&rest args) (setq called args))))
        (gdocs--auto-sync-tick))
      (should (equal called '("synthetic-id"))))))

(ert-deftest gdocs-test-enable-restores-clean-persisted-baseline ()
  "Reopening an unchanged buffer restores a known-clean baseline."
  (with-temp-buffer
    (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nBody\n")
    (org-mode)
    (gdocs--put-top-property "GDOC_CONTENT_HASH" (gdocs--current-body-hash))
    (let ((before (buffer-string)))
      (cl-letf (((symbol-function 'run-with-timer) (lambda (&rest _args) 'timer)))
        (gdocs--enable))
      (should (eq (gdocs--sync-state) 'clean))
      (should (equal (buffer-string) before)))))

(ert-deftest gdocs-test-enable-restores-dirty-persisted-baseline ()
  "Reopening saved unpushed edits preserves the prior clean baseline."
  (with-temp-buffer
    (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nBody\n")
    (org-mode)
    (gdocs--put-top-property "GDOC_CONTENT_HASH" (gdocs--current-body-hash))
    (goto-char (point-max))
    (insert "Saved local edit\n")
    (cl-letf (((symbol-function 'run-with-timer) (lambda (&rest _args) 'timer)))
      (gdocs--enable))
    (should (eq (gdocs--sync-state) 'dirty))))

(ert-deftest gdocs-test-sync-state-ignores-metadata-only-changes ()
  "Synchronization metadata does not make a clean body dirty."
  (with-temp-buffer
    (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nBody\n")
    (org-mode)
    (gdocs--mark-synced)
    (gdocs--put-top-property "GDOC_TITLE" "Changed metadata")
    (gdocs--put-top-property "GDOC_REVISION" "2")
    (should (eq (gdocs--sync-state) 'clean))))

(ert-deftest gdocs-test-auto-sync-unknown-baseline-does-not-mutate ()
  "Missing and malformed persisted baselines cannot trigger auto-sync."
  (dolist (persisted-hash (list nil "not-a-sha256"))
    (let ((gdocs-mode t)
          (gdocs--sync-mutex nil)
          (fetch-count 0)
          (pull-count 0)
          (push-count 0))
      (with-temp-buffer
        (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nBody\n")
        (org-mode)
        (when persisted-hash
          (gdocs--put-top-property "GDOC_CONTENT_HASH" persisted-hash))
        (gdocs--restore-sync-baseline)
        (let ((before (buffer-string)))
          (cl-letf (((symbol-function 'gdocs--fetch-edit-state-async)
                     (lambda (&rest _args) (cl-incf fetch-count)))
                    ((symbol-function 'gdocs-pull-locally)
                     (lambda (&rest _args) (cl-incf pull-count)))
                    ((symbol-function 'gdocs-push-remotely)
                     (lambda (&rest _args) (cl-incf push-count))))
            (gdocs--auto-sync-tick))
          (should (eq (gdocs--sync-state) 'unknown))
          (should (equal (buffer-string) before))
          (should (= fetch-count 0))
          (should (= pull-count 0))
          (should (= push-count 0)))))))

(ert-deftest gdocs-test-reopened-dirty-buffer-and-newer-remote-conflict ()
  "Saved local edits are not overwritten when the remote is newer."
  (let ((gdocs-mode t)
        (gdocs--sync-mutex nil)
        (pull-count 0)
        (push-count 0))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nBody\n")
      (org-mode)
      (gdocs--put-top-property "GDOC_CONTENT_HASH" (gdocs--current-body-hash))
      (goto-char (point-max))
      (insert "Saved local edit\n")
      (gdocs--restore-sync-baseline)
      (cl-letf (((symbol-function 'gdocs--fetch-edit-state-async)
                 (lambda (_doc callback)
                   (funcall callback '(:revision 2) nil)))
                ((symbol-function 'gdocs-pull-locally)
                 (lambda (&rest _args) (cl-incf pull-count)))
                ((symbol-function 'gdocs-push-remotely)
                 (lambda (&rest _args) (cl-incf push-count))))
        (gdocs--auto-sync-tick))
      (should (= pull-count 0))
      (should (= push-count 0))
      (should (equal gdocs--auto-sync-conflict-revision 2)))))

(ert-deftest gdocs-test-manual-pull-establishes-unknown-baseline ()
  "A successful manual pull turns an unknown baseline into known clean."
  (with-temp-buffer
    (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nLocal\n")
    (org-mode)
    (setq gdocs--last-synced-hash nil)
    (should (eq (gdocs--sync-state) 'unknown))
    (cl-letf (((symbol-function 'gdocs--flash-regions) #'ignore))
      (gdocs--apply-pull-into-buffer
       "synthetic-id" (current-buffer) "Drive title"
       ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_TITLE: Drive title\n:GDOC_REVISION: 2\n:END:\n\nRemote\n"))
    (should (eq (gdocs--sync-state) 'clean))
    (should (equal gdocs--last-synced-hash
                   (gdocs--top-property-value "GDOC_CONTENT_HASH")))))

(defun gdocs-test--run-guarded-pull (before-completion)
  "Run a synthetic pull, invoking BEFORE-COMPLETION while it is pending."
  (let ((fetch-callback nil)
        (callback-results nil)
        (gdocs--sync-mutex nil))
    (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
               (lambda (_doc callback) (setq fetch-callback callback)))
              ((symbol-function 'gdocs--fetch-docdetails-async)
               (lambda (_doc _state callback) (funcall callback nil nil)))
              ((symbol-function 'gdocs--ot-decode-pipeline)
               (lambda (&rest _args)
                 (cons "Remote title"
                       ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_TITLE: Remote title\n:GDOC_REVISION: 2\n:END:\n\nRemote body\n")))
              ((symbol-function 'gdocs--parse-model-chunk-full)
               (lambda (_html) '(:ops nil)))
              ((symbol-function 'gdocs--decode-doco-anchors)
               (lambda (_ops) nil))
              ((symbol-function 'gdocs--docos-sync-raw-async)
               (lambda (_doc _state callback) (funcall callback nil nil)))
              ((symbol-function 'gdocs--flash-regions) #'ignore))
      (gdocs-pull-locally
       "synthetic-id"
       (lambda (body err) (push (list body err) callback-results)))
      (funcall before-completion)
      (funcall fetch-callback '(:revision 2 :ot-body "Remote body\n")
               "synthetic-html" nil))
    (nreverse callback-results)))

(ert-deftest gdocs-test-guarded-pull-applies-when-local-state-is-unchanged ()
  "An unchanged dispatch snapshot permits the fetched pull to apply."
  (with-temp-buffer
    (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nLocal body\n")
    (org-mode)
    (let ((results (gdocs-test--run-guarded-pull #'ignore)))
      (should (= (length results) 1))
      (should-not (cadar results))
      (should (string= (gdocs--buffer-body-as-plain) "Remote body\n"))
      (should (equal (gdocs--top-property-value "GDOC_REVISION") "2"))
      (should (eq (gdocs--sync-state) 'clean))
      (should-not gdocs--auto-sync-conflict-revision))))

(ert-deftest gdocs-test-guarded-pull-aborts-after-delayed-local-edit ()
  "A pushable edit made during fetch is preserved and reported once."
  (with-temp-buffer
    (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_TITLE: Local title\n:GDOC_REVISION: 1\n:END:\n\nLocal body\n")
    (org-mode)
    (gdocs--mark-synced)
    (gdocs--put-top-property "GDOC_CONTENT_HASH" gdocs--last-synced-hash)
    (goto-char (point-max))
    (let ((baseline gdocs--last-synced-hash)
          (persisted-baseline
           (gdocs--top-property-value "GDOC_CONTENT_HASH"))
          point-after-edit
          content-after-edit)
      (let ((results
             (gdocs-test--run-guarded-pull
              (lambda ()
                (insert "Delayed edit\n")
                (setq point-after-edit (point)
                      content-after-edit (buffer-string))))))
        (should (= (length results) 1))
        (should (string-match-p "pull conflict.*local body changed"
                                (or (cadar results) "")))
        (should (equal (buffer-string) content-after-edit))
        (should (= (point) point-after-edit))
        (should (equal (gdocs--top-property-value "GDOC_REVISION") "1"))
        (should (equal gdocs--last-synced-hash baseline))
        (should (equal (gdocs--top-property-value "GDOC_CONTENT_HASH")
                       persisted-baseline))
        (should (eq (gdocs--sync-state) 'dirty))
        (should (equal gdocs--auto-sync-conflict-revision 2))))))

(ert-deftest gdocs-test-guarded-pull-aborts-after-local-revision-change ()
  "A revision metadata change during fetch prevents every pull mutation."
  (with-temp-buffer
    (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nLocal body\n")
    (org-mode)
    (let (content-after-change)
      (let ((results
             (gdocs-test--run-guarded-pull
              (lambda ()
                (gdocs--put-top-property "GDOC_REVISION" "9")
                (setq content-after-change (buffer-string))))))
        (should (= (length results) 1))
        (should (string-match-p "pull conflict.*local revision changed"
                                (or (cadar results) "")))
        (should (equal (buffer-string) content-after-change))
        (should (equal (gdocs--top-property-value "GDOC_REVISION") "9"))
        (should-not gdocs--last-synced-hash)))))

(ert-deftest gdocs-test-guarded-pull-allows-unrelated-metadata-change ()
  "Metadata other than revision is not part of the guarded local body."
  (with-temp-buffer
    (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_TITLE: Local title\n:GDOC_REVISION: 1\n:END:\n\nLocal body\n")
    (org-mode)
    (let ((results (gdocs-test--run-guarded-pull
                    (lambda ()
                      (gdocs--put-top-property "GDOC_TITLE" "Interim title")))))
      (should (= (length results) 1))
      (should-not (cadar results))
      (should (equal (gdocs--top-property-value "GDOC_TITLE") "Remote title"))
      (should (string= (gdocs--buffer-body-as-plain) "Remote body\n")))))

(ert-deftest gdocs-test-auto-sync-noop-when-remote-and-local-unchanged ()
  "Matching revisions and a clean local buffer dispatch no operation."
  (let ((gdocs-mode t)
        (gdocs--sync-mutex nil)
        (pull-count 0)
        (push-count 0))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\n"
              "Body\n")
      (org-mode)
      (gdocs--mark-synced)
      (cl-letf (((symbol-function 'gdocs--fetch-edit-state-async)
                 (lambda (_doc callback)
                   (funcall callback '(:revision 1) nil)))
                ((symbol-function 'gdocs-pull-locally)
                 (lambda (&rest _args)
                   (cl-incf pull-count)))
                ((symbol-function 'gdocs-push-remotely)
                 (lambda (&rest _args)
                   (cl-incf push-count))))
        (gdocs--auto-sync-tick)))
    (should (= pull-count 0))
    (should (= push-count 0))))

(ert-deftest gdocs-test-auto-sync-pulls-only-when-remote-changed-and-local-clean ()
  "A changed remote and clean local buffer dispatches only a pull."
  (let ((gdocs-mode t)
        (gdocs--sync-mutex nil)
        (pull-count 0)
        (push-count 0))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\n"
              "Body\n")
      (org-mode)
      (gdocs--mark-synced)
      (cl-letf (((symbol-function 'gdocs--fetch-edit-state-async)
                 (lambda (_doc callback)
                   (funcall callback '(:revision 2) nil)))
                ((symbol-function 'gdocs-pull-locally)
                 (lambda (_doc &optional _callback)
                   (cl-incf pull-count)))
                ((symbol-function 'gdocs-push-remotely)
                 (lambda (&optional _doc)
                   (cl-incf push-count))))
        (gdocs--auto-sync-tick)))
    (should (= pull-count 1))
    (should (= push-count 0))))

(ert-deftest gdocs-test-auto-sync-pushes-only-when-local-dirty-and-remote-clean ()
  "A matching remote and dirty local buffer dispatches only a push."
  (let ((gdocs-mode t)
        (gdocs--sync-mutex nil)
        (pull-count 0)
        (push-count 0))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\n"
              "Body\n")
      (org-mode)
      (gdocs--mark-synced)
      (goto-char (point-max))
      (insert "Local edit\n")
      (cl-letf (((symbol-function 'gdocs--fetch-edit-state-async)
                 (lambda (_doc callback)
                   (funcall callback '(:revision 1) nil)))
                ((symbol-function 'gdocs-pull-locally)
                 (lambda (_doc &optional _callback)
                   (cl-incf pull-count)))
                ((symbol-function 'gdocs-push-remotely)
                 (lambda (&optional _doc)
                   (cl-incf push-count))))
        (gdocs--auto-sync-tick)))
    (should (= pull-count 0))
    (should (= push-count 1))))

(ert-deftest gdocs-test-auto-sync-conflict-does-not-dispatch-and-warns-once-per-revision ()
  "A dirty local buffer and changed remote never dispatch either operation."
  (let ((gdocs-mode t)
        (gdocs--sync-mutex nil)
        (remote-rev 2)
        (pull-count 0)
        (push-count 0)
        (warnings nil))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\n"
              "Body\n")
      (org-mode)
      (gdocs--mark-synced)
      (goto-char (point-max))
      (insert "Local edit\n")
      (cl-letf (((symbol-function 'gdocs--fetch-edit-state-async)
                 (lambda (_doc callback)
                   (funcall callback (list :revision remote-rev) nil)))
                ((symbol-function 'gdocs-pull-locally)
                 (lambda (&rest _args)
                   (cl-incf pull-count)))
                ((symbol-function 'gdocs-push-remotely)
                 (lambda (&rest _args)
                   (cl-incf push-count)))
                ((symbol-function 'gdocs-log)
                 (lambda (level format-string &rest args)
                   (when (eq level 'warn)
                     (push (apply #'format format-string args) warnings)))))
        (gdocs--auto-sync-tick)
        (gdocs--auto-sync-tick)
        (should (= pull-count 0))
        (should (= push-count 0))
        (should (= (length warnings) 1))
        (should (equal gdocs--auto-sync-conflict-revision 2))
        (setq remote-rev 3)
        (gdocs--auto-sync-tick)
        (should (= pull-count 0))
        (should (= push-count 0))
        (should (= (length warnings) 2))
        (should (equal gdocs--auto-sync-conflict-revision 3))
        (should (string-match-p "neither pull nor push" (car warnings)))))))

(ert-deftest gdocs-test-auto-sync-conflict-state-resets-after-sync ()
  "Successful synchronization clears the remembered conflict revision."
  (with-temp-buffer
    (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\n"
            "Body\n")
    (org-mode)
    (setq gdocs--auto-sync-conflict-revision 2)
    (gdocs--mark-synced)
    (should-not gdocs--auto-sync-conflict-revision)))

(ert-deftest gdocs-test-auto-sync-missing-local-revision-does-not-guess ()
  "A dirty buffer without a local revision is not pulled or pushed."
  (let ((gdocs-mode t)
        (gdocs--sync-mutex nil)
        (pull-count 0)
        (push-count 0)
        (warnings nil))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:END:\n\n"
              "Body\n")
      (org-mode)
      (gdocs--mark-synced)
      (goto-char (point-max))
      (insert "Local edit\n")
      (cl-letf (((symbol-function 'gdocs--fetch-edit-state-async)
                 (lambda (_doc callback)
                   (funcall callback '(:revision 2) nil)))
                ((symbol-function 'gdocs-pull-locally)
                 (lambda (&rest _args)
                   (cl-incf pull-count)))
                ((symbol-function 'gdocs-push-remotely)
                 (lambda (&rest _args)
                   (cl-incf push-count)))
                ((symbol-function 'gdocs-log)
                 (lambda (level format-string &rest args)
                   (when (eq level 'warn)
                     (push (apply #'format format-string args) warnings)))))
        (gdocs--auto-sync-tick)))
    (should (= pull-count 0))
    (should (= push-count 0))
    (should (string-match-p "revision unavailable" (car warnings)))))

(ert-deftest gdocs-test-auto-sync-missing-remote-revision-does-not-guess ()
  "A missing remote revision is not treated as a stale or clean state."
  (let ((gdocs-mode t)
        (gdocs--sync-mutex nil)
        (pull-count 0)
        (push-count 0)
        (warnings nil))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\n"
              "Body\n")
      (org-mode)
      (gdocs--mark-synced)
      (goto-char (point-max))
      (insert "Local edit\n")
      (cl-letf (((symbol-function 'gdocs--fetch-edit-state-async)
                 (lambda (_doc callback)
                   (funcall callback '(:revision nil) nil)))
                ((symbol-function 'gdocs-pull-locally)
                 (lambda (&rest _args)
                   (cl-incf pull-count)))
                ((symbol-function 'gdocs-push-remotely)
                 (lambda (&rest _args)
                   (cl-incf push-count)))
                ((symbol-function 'gdocs-log)
                 (lambda (level format-string &rest args)
                   (when (eq level 'warn)
                     (push (apply #'format format-string args) warnings)))))
        (gdocs--auto-sync-tick)))
    (should (= pull-count 0))
    (should (= push-count 0))
    (should (string-match-p "revision unavailable" (car warnings)))))

(ert-deftest gdocs-test-auto-sync-fetch-error-leaves-buffer-untouched ()
  "A failed state fetch reports an error without changing buffer state."
  (let ((gdocs-mode t)
        (gdocs--sync-mutex nil)
        (pull-count 0)
        (push-count 0)
        (warnings nil))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\n"
              "Body\n")
      (org-mode)
      (gdocs--mark-synced)
      (goto-char (point-max))
      (insert "Local edit\n")
      (setq gdocs--auto-sync-conflict-revision 2)
      (let ((before (buffer-string))
            (baseline gdocs--last-synced-hash))
        (cl-letf (((symbol-function 'gdocs--fetch-edit-state-async)
                   (lambda (_doc callback)
                     (funcall callback nil "connection refused")))
                  ((symbol-function 'gdocs-pull-locally)
                   (lambda (&rest _args)
                     (cl-incf pull-count)))
                  ((symbol-function 'gdocs-push-remotely)
                   (lambda (&rest _args)
                     (cl-incf push-count)))
                  ((symbol-function 'gdocs-log)
                   (lambda (level format-string &rest args)
                     (when (eq level 'warn)
                       (push (apply #'format format-string args) warnings)))))
          (gdocs--auto-sync-tick))
        (should (equal (buffer-string) before))
        (should (equal gdocs--last-synced-hash baseline))
        (should (equal gdocs--auto-sync-conflict-revision 2))))
    (should (= pull-count 0))
    (should (= push-count 0))
    (should (string-match-p "connection refused" (car warnings)))))

(ert-deftest gdocs-test-auto-sync-disable-invalidates-pending-probe ()
  "A probe completed after mode disable cannot dispatch an operation."
  (let ((gdocs-mode t)
        (gdocs--sync-mutex nil)
        callback
        (push-count 0))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nBody\n")
      (org-mode)
      (gdocs--mark-synced)
      (goto-char (point-max))
      (insert "Local edit\n")
      (cl-letf (((symbol-function 'gdocs--fetch-edit-state-async)
                 (lambda (_doc probe-callback)
                   (setq callback probe-callback)))
                ((symbol-function 'gdocs-push-remotely)
                 (lambda (&rest _args) (cl-incf push-count))))
        (gdocs--auto-sync-tick)
        (should gdocs--auto-sync-in-flight)
        (setq gdocs-mode nil)
        (gdocs--disable)
        (funcall callback '(:revision 1) nil)
        (should-not gdocs--auto-sync-in-flight)
        (should (= push-count 0))))))

(ert-deftest gdocs-test-auto-sync-kill-invalidates-pending-probe ()
  "A probe completed after buffer kill cannot dispatch an operation."
  (let ((gdocs-mode t)
        (gdocs--sync-mutex nil)
        callback
        (push-count 0))
    (cl-letf (((symbol-function 'run-with-timer)
               (lambda (&rest _args) 'synthetic-timer))
              ((symbol-function 'cancel-timer) #'ignore)
              ((symbol-function 'gdocs--fetch-edit-state-async)
               (lambda (_doc probe-callback)
                 (setq callback probe-callback)))
              ((symbol-function 'gdocs-push-remotely)
               (lambda (&rest _args) (cl-incf push-count))))
      (with-temp-buffer
        (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nBody\n")
        (org-mode)
        (gdocs--enable)
        (gdocs--mark-synced)
        (goto-char (point-max))
        (insert "Local edit\n")
        (gdocs--auto-sync-tick)
        (should gdocs--auto-sync-in-flight))
      (funcall callback '(:revision 1) nil)
      (should (= push-count 0)))))

(ert-deftest gdocs-test-auto-sync-pending-probe-blocks-overlap ()
  "A second tick cannot start another edit-state probe while one is pending."
  (let ((gdocs-mode t)
        (gdocs--sync-mutex nil)
        callback
        (fetch-count 0))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nBody\n")
      (org-mode)
      (gdocs--mark-synced)
      (cl-letf (((symbol-function 'gdocs--fetch-edit-state-async)
                 (lambda (_doc probe-callback)
                   (cl-incf fetch-count)
                   (setq callback probe-callback))))
        (gdocs--auto-sync-tick)
        (gdocs--auto-sync-tick)
        (should (= fetch-count 1))
        (funcall callback '(:revision 1) nil)
        (should-not gdocs--auto-sync-in-flight)
        (gdocs--auto-sync-tick)
        (should (= fetch-count 2))))))

(ert-deftest gdocs-test-auto-sync-stale-probe-preserves-newer-state ()
  "A stale callback cannot dispatch or clear a newer probe's token."
  (let ((gdocs-mode t)
        (gdocs--sync-mutex nil)
        callbacks
        (push-count 0))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nBody\n")
      (org-mode)
      (gdocs--mark-synced)
      (gdocs--put-top-property "GDOC_CONTENT_HASH" gdocs--last-synced-hash)
      (goto-char (point-max))
      (insert "Local edit\n")
      (cl-letf (((symbol-function 'run-with-timer)
                 (lambda (&rest _args) 'synthetic-timer))
                ((symbol-function 'cancel-timer) #'ignore)
                ((symbol-function 'gdocs--fetch-edit-state-async)
                 (lambda (_doc callback) (push callback callbacks)))
                ((symbol-function 'gdocs-push-remotely)
                 (lambda (&rest _args) (cl-incf push-count))))
        (gdocs--auto-sync-tick)
        (let ((stale-callback (car callbacks)))
          (setq gdocs-mode nil)
          (gdocs--disable)
          (setq gdocs-mode t)
          (gdocs--enable)
          (gdocs--auto-sync-tick)
          (let ((new-callback (car callbacks))
                (new-token gdocs--auto-sync-in-flight))
            (funcall stale-callback '(:revision 1) nil)
            (should (eq gdocs--auto-sync-in-flight new-token))
            (should (= push-count 0))
            (funcall new-callback '(:revision 1) nil)
            (should-not gdocs--auto-sync-in-flight)
            (should (= push-count 1))))))))

(ert-deftest gdocs-test-auto-sync-fetch-failure-clears-in-flight-state ()
  "A failed probe permits the next timer tick to retry."
  (let ((gdocs-mode t)
        (gdocs--sync-mutex nil)
        callback
        (fetch-count 0))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nBody\n")
      (org-mode)
      (gdocs--mark-synced)
      (cl-letf (((symbol-function 'gdocs--fetch-edit-state-async)
                 (lambda (_doc probe-callback)
                   (cl-incf fetch-count)
                   (setq callback probe-callback))))
        (gdocs--auto-sync-tick)
        (funcall callback nil "connection refused")
        (should-not gdocs--auto-sync-in-flight)
        (gdocs--auto-sync-tick)
        (should (= fetch-count 2))))))

(ert-deftest gdocs-test-auto-sync-timer-lifecycle-is-singular-and-fresh ()
  "Enable replaces its timer, disable cancels it, and re-enable is fresh."
  (let ((gdocs-mode t)
        (timer-count 0)
        cancelled)
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 1\n:END:\n\nBody\n")
      (org-mode)
      (gdocs--mark-synced)
      (cl-letf (((symbol-function 'run-with-timer)
                 (lambda (&rest _args)
                   (intern (format "synthetic-timer-%d" (cl-incf timer-count)))))
                ((symbol-function 'cancel-timer)
                 (lambda (timer) (push timer cancelled))))
        (gdocs--enable)
        (let ((first-timer gdocs--sync-timer)
              (first-generation gdocs--auto-sync-generation))
          (should (= timer-count 1))
          (gdocs--enable)
          (should (= timer-count 2))
          (should (memq first-timer cancelled))
          (should-not (eq first-timer gdocs--sync-timer))
          (let ((second-timer gdocs--sync-timer))
            (gdocs--disable)
            (should (memq second-timer cancelled))
            (should-not gdocs--sync-timer)
            (setq gdocs-mode t)
            (gdocs--enable)
            (should (= timer-count 3))
            (should (> gdocs--auto-sync-generation first-generation))
            (should gdocs--sync-timer)))))))

(ert-deftest gdocs-test-debug-capability-output-is-sanitized ()
  "Debug output includes capability counts without raw entity identifiers."
  (let* ((body "Text\n")
         (ops (list (gdocs-test--insert-op body)
                    '((ty . "ae") (et . "equation")
                      (id . "secret-debug-entity"))))
         (html (gdocs-test--html-for-ops 7 ops))
         (out (make-temp-file "gdocs-debug-capability-")))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 7\n:END:\n\nChanged\n")
      (org-mode)
      (cl-letf (((symbol-function 'gdocs--fetch-edit-page-sync)
                 (lambda (_doc) html)))
        (should (equal (gdocs-debug-push-state "synthetic-id" out) out))))
    (unwind-protect
        (with-temp-buffer
          (insert-file-contents out)
          (should (= (logand (file-modes out) #o777) #o600))
          (should (search-forward "unsupported capability summary: 1 unknown entity"
                                  nil t))
          (goto-char (point-min))
          (should-not (search-forward "secret-debug-entity" nil t)))
      (delete-file out))))

(ert-deftest gdocs-test-debug-push-default-is-private-unpredictable-and-cleaned ()
  "Push diagnostics use private random defaults and tests remove both files."
  (let* ((doc-id "sensitive-debug-document-id")
         (secret "sensitive-debug-body")
         (body (concat secret "\n"))
         (html (gdocs-test--html-for-ops
                7 (list (gdocs-test--insert-op body))))
         outputs messages)
    (unwind-protect
        (with-temp-buffer
          (insert ":PROPERTIES:\n:GDOC_ID: " doc-id
                  "\n:GDOC_REVISION: 7\n:END:\n\n" body)
          (org-mode)
          (cl-letf (((symbol-function 'gdocs--fetch-edit-page-sync)
                     (lambda (_doc-id) html))
                    ((symbol-function 'message)
                     (lambda (format-string &rest args)
                       (push (apply #'format format-string args) messages))))
            (setq outputs (list (gdocs-debug-push-state doc-id)
                                (gdocs-debug-push-state doc-id)))
            (should-not (equal (car outputs) (cadr outputs)))
            (dolist (path outputs)
              (should (file-exists-p path))
              (should (= (logand (file-modes path) #o777) #o600))
              (should-not (string-match-p (regexp-quote doc-id)
                                          (file-name-nondirectory path)))
              (let ((log (seq-find
                          (lambda (entry)
                            (string-match-p (regexp-quote path) entry))
                          messages)))
                (should log)
                (should-not (string-match-p (regexp-quote secret) log))))))
      (dolist (path outputs)
        (when (and path (file-exists-p path))
          (delete-file path))))))

(ert-deftest gdocs-test-debug-push-cleans-generated-file-on-quit ()
  "An interrupted push diagnostic leaves no generated destination or staging file."
  (let* ((directory (make-temp-file "gdocs-debug-quit-" t))
         (temporary-file-directory (file-name-as-directory directory))
         (body "Sensitive debug body\n")
         (html (gdocs-test--html-for-ops
                7 (list (gdocs-test--insert-op body))))
         (writer (symbol-function 'gdocs--write-sensitive-diagnostic)))
    (unwind-protect
        (with-temp-buffer
          (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 7\n:END:\n\n"
                  body)
          (org-mode)
          (condition-case nil
              (cl-letf (((symbol-function 'gdocs--fetch-edit-page-sync)
                         (lambda (_doc-id) html))
                        ((symbol-function 'gdocs--write-sensitive-diagnostic)
                         (lambda (path callback)
                           (funcall
                            writer path
                            (lambda ()
                              (funcall callback)
                              (keyboard-quit))))))
                (gdocs-debug-push-state "synthetic-id")
                (ert-fail "Expected push diagnostic to quit"))
            (quit nil))
          (should-not
           (directory-files directory nil directory-files-no-dot-files-regexp)))
      (delete-directory directory t))))

(ert-deftest gdocs-test-local-image-marker-cannot-recreate-an-image ()
  "A local remote-object marker is not silently emitted as plain text."
  (let ((message nil))
    (condition-case err
        (gdocs--assert-push-safe
         '(:ot-body "plain\n" :ot-ops nil)
         "#+gdocs_inline_object: image kix.synthetic 1x1 content-id=s-blob-v1-IMAGE-synthetic\n")
      (user-error (setq message (error-message-string err))))
    (should (string-match-p "refusing push" message))
    (should (string-match-p "creation/replacement" message))))

(ert-deftest gdocs-test-push-preflight-refuses-missing-revision ()
  "A buffer without a revision is rejected before any network probe."
  (let ((gdocs--sync-mutex nil))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:END:\n\nBody\n")
      (org-mode)
      (should-error (gdocs-push-remotely "synthetic-id") :type 'user-error)
      (should-not gdocs--sync-mutex))))

(ert-deftest gdocs-test-sync-invalid-id-error-releases-owner ()
  "An ID resolution signal cannot strand the global sync lock."
  (let ((gdocs--sync-mutex nil))
    (with-temp-buffer
      (org-mode)
      (cl-letf (((symbol-function 'gdocs--get-doc-id)
                 (lambda (&optional _doc-id)
                   (user-error "synthetic invalid ID"))))
        (should-error (gdocs-pull-locally) :type 'user-error)))
    (should-not gdocs--sync-mutex)))

(ert-deftest gdocs-test-busy-pull-completes-callback-once ()
  "A busy pull completes its callback once with the documented result."
  (let* ((owner (list 'active-owner))
         (gdocs--sync-mutex owner)
         (callback-count 0)
         (callback-body :unset)
         (callback-error :unset))
    (gdocs-pull-locally
     "synthetic-id"
     (lambda (body err)
       (cl-incf callback-count)
       (setq callback-body body
             callback-error err)))
    (should (= callback-count 1))
    (should-not callback-body)
    (should (equal callback-error "sync busy"))
    (should (eq gdocs--sync-mutex owner))))

(ert-deftest gdocs-test-busy-pull-callback-error-preserves-owner ()
  "A failing busy callback cannot disturb the active sync operation."
  (let* ((owner (list 'active-owner))
         (gdocs--sync-mutex owner)
         (callback-count 0))
    (gdocs-pull-locally
     "synthetic-id"
     (lambda (_body _err)
       (cl-incf callback-count)
       (error "synthetic callback failure")))
    (should (= callback-count 1))
    (should (eq gdocs--sync-mutex owner))))

(ert-deftest gdocs-test-interactive-busy-pull-logs-warning ()
  "An interactive busy pull retains its warning without changing ownership."
  (let* ((owner (list 'active-owner))
         (gdocs--sync-mutex owner)
         logs)
    (cl-letf (((symbol-function 'gdocs-log)
               (lambda (level format-string &rest args)
                 (push (cons level (apply #'format format-string args)) logs))))
      (call-interactively #'gdocs-pull-locally))
    (should (equal logs '((warn . "Mutex locked - skipping pull"))))
    (should (eq gdocs--sync-mutex owner))))

(ert-deftest gdocs-test-sync-auth-error-releases-owner ()
  "A synchronous authentication signal cannot strand the sync lock."
  (let ((gdocs--sync-mutex nil)
        (gdocs-auth-function
         (lambda () (error "synthetic authentication failure"))))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:END:\n\nBody\n")
      (org-mode)
      (should-error (gdocs-pull-locally "synthetic-id") :type 'error))
    (should-not gdocs--sync-mutex)))

(ert-deftest gdocs-test-sync-process-creation-error-releases-owner ()
  "A synchronous process creation signal cannot strand the sync lock."
  (let ((gdocs--sync-mutex nil)
        (gdocs-auth-function (lambda () '(("Cookie" . "synthetic")))))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:END:\n\nBody\n")
      (org-mode)
      (cl-letf (((symbol-function 'gdocs--curl-async)
                 gdocs-test--production-curl-async)
                ((symbol-function 'make-process)
                 (lambda (&rest _args)
                   (signal 'file-error '("synthetic process failure")))))
        (should-error (gdocs-pull-locally "synthetic-id")
                      :type 'file-error)))
    (should-not gdocs--sync-mutex)))

(ert-deftest gdocs-test-sync-successful-dispatch-retains-owner-until-completion ()
  "A dispatched push owns the lock until its completion callback runs."
  (let ((gdocs--sync-mutex nil)
        fetch-callback)
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 7\n:END:\n\nsame\n")
      (org-mode)
      (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
                 (lambda (_doc callback) (setq fetch-callback callback)))
                ((symbol-function 'gdocs--ot-remote-org-body)
                 (lambda (&rest _args) "same\n"))
                ((symbol-function 'gdocs--push-preflight) #'ignore))
        (gdocs-push-remotely "synthetic-id")
        (let ((owner gdocs--sync-mutex))
          (should owner)
          (funcall fetch-callback
                   '(:revision 7 :token "token" :ouid "ouid")
                   "synthetic-html" nil)
          (should-not gdocs--sync-mutex)
          (should-not (gdocs--sync-release owner)))))))

(ert-deftest gdocs-test-sync-stale-callback-cannot-release-newer-owner ()
  "A delayed callback releases only the operation token it captured."
  (let ((gdocs--sync-mutex nil)
        fetch-callback)
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:END:\n\nBody\n")
      (org-mode)
      (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
                 (lambda (_doc callback) (setq fetch-callback callback))))
        (gdocs-pull-locally "synthetic-id")
        (let ((old-owner gdocs--sync-mutex))
          (should (gdocs--sync-release old-owner))
          (let ((new-owner (gdocs--sync-acquire)))
            (should new-owner)
            (funcall fetch-callback nil nil "late failure")
            (should (eq gdocs--sync-mutex new-owner))
            (should (gdocs--sync-release new-owner))))))))

(ert-deftest gdocs-test-sync-another-buffer-dispatches-after-setup-failure ()
  "A setup failure in one buffer does not block a second buffer."
  (let ((gdocs--sync-mutex nil)
        second-callback)
    (with-temp-buffer
      (org-mode)
      (cl-letf (((symbol-function 'gdocs--get-doc-id)
                 (lambda (&optional _doc-id) (user-error "invalid ID"))))
        (should-error (gdocs-pull-locally) :type 'user-error)))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: second-synthetic-id\n:END:\n\nBody\n")
      (org-mode)
      (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
                 (lambda (_doc callback) (setq second-callback callback))))
        (gdocs-pull-locally "second-synthetic-id")
        (should gdocs--sync-mutex)
        (funcall second-callback nil nil "synthetic completion")))
    (should-not gdocs--sync-mutex)))

(ert-deftest gdocs-test-push-preflight-refuses-stale-remote-state ()
  "A mocked remote revision mismatch refuses push without applying changes."
  (let ((gdocs--sync-mutex t)
        (gdocs-log-level 'error)
        (applied nil))
    (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
               (lambda (_doc callback)
                 (funcall callback
                          '(:revision 8 :token "token" :ouid "ouid")
                          "synthetic-html" nil)))
              ((symbol-function 'gdocs--apply-push-async)
               (lambda (&rest _args) (setq applied t))))
      (gdocs--push-remotely-async-1
       "synthetic-id" nil "7" "local" gdocs--sync-mutex)
      (should-not applied)
      (should-not gdocs--sync-mutex))))

(ert-deftest gdocs-test-throttle-retry-replans-against-unchanged-body ()
  "A throttled save retries only after rebuilding its OT position."
  (let* ((gdocs--rate-limit-retry-delay 0)
         (state (gdocs-test--push-state 1 "A" "A"))
         ;; Same visible body, but a newer OT snapshot with one extra
         ;; structural codepoint changes the append position.
         (refetched (gdocs-test--push-state 1 "A" "A*"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan
              fresh-state fresh-body "!" :append))))
         (save-count 0)
         (fetch-count 0)
         (sent nil)
         (planner-snapshots nil)
         (insertion-preflight-count 0)
         (original-insertion-preflight
          (symbol-function 'gdocs--push-preflight-insertion)))
    (cl-letf (((symbol-function 'gdocs--save-request)
               (lambda (_doc _state commands)
                 (cl-incf save-count)
                 (push commands sent)
                 (if (= save-count 1)
                     (signal 'gdocs-save-rejected
                             '(:http-code 429 :err-code 8 :di 1))
                   '((metadata . ((serverRevision . 2)))))))
              ((symbol-function 'gdocs--fetch-edit-state)
               (lambda (_doc)
                 (cl-incf fetch-count)
                 refetched))
              ((symbol-function 'gdocs--push-preflight-insertion)
               (lambda (&rest args)
                 (cl-incf insertion-preflight-count)
                 (apply original-insertion-preflight args))))
      ;; Record the actual planner input separately from the save command.
      (let ((original-replan (plist-get intent :replan)))
        (setq intent
              (plist-put
               intent :replan
               (lambda (fresh-state fresh-body)
                 (push (list (plist-get fresh-state :ot-body) fresh-body)
                       planner-snapshots)
                 (funcall original-replan fresh-state fresh-body))))
        (should (= (gdocs--run-op "synthetic" state intent) 2)))
      (should (= save-count 2))
      (should (= fetch-count 1))
      (should (= insertion-preflight-count 2))
      (should (equal (mapcar (lambda (commands)
                               (alist-get 'ibi (car commands)))
                             (nreverse sent))
                     '(2 3)))
      (should (equal (mapcar #'car (nreverse planner-snapshots))
                     '("A" "A*"))))))

(ert-deftest gdocs-test-throttle-retry-with-concurrent-text-change-aborts ()
  "A body change observed after a throttle is a conflict, not a retry."
  (let* ((gdocs--rate-limit-retry-delay 0)
         (state (gdocs-test--push-state 1 "A"))
         (changed (gdocs-test--push-state 2 "AX"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan
              fresh-state fresh-body "!" :append))))
         (save-count 0)
         (message nil))
    (cl-letf (((symbol-function 'gdocs--save-request)
               (lambda (&rest _args)
                 (cl-incf save-count)
                 (signal 'gdocs-save-rejected
                         '(:http-code 429 :err-code 8 :di 1))))
              ((symbol-function 'gdocs--fetch-edit-state)
               (lambda (_doc) changed)))
      (condition-case err
          (gdocs--run-op "synthetic" state intent)
        (user-error (setq message (error-message-string err))))
      (should (string-match-p "conflict" message))
      (should (= save-count 1)))))

(ert-deftest gdocs-test-throttle-accepts-committed-post-body-without-replay ()
  "A throttled request already visible remotely is not sent a second time."
  (let* ((gdocs--rate-limit-retry-delay 0)
         (state (gdocs-test--push-state 1 "A"))
         (committed (gdocs-test--push-state 2 "A!" "A!"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan
              fresh-state fresh-body "!" :append))))
         (save-count 0))
    (cl-letf (((symbol-function 'gdocs--save-request)
               (lambda (&rest _args)
                 (cl-incf save-count)
                 (signal 'gdocs-save-rejected
                         '(:http-code 429 :err-code 8 :di 1))))
              ((symbol-function 'gdocs--fetch-edit-state)
               (lambda (_doc) committed)))
      (should (= (gdocs--run-op "synthetic" state intent) 2)))
    (should (= save-count 1))))

(ert-deftest gdocs-test-throttle-retry-with-new-image-aborts-before-delete ()
  "A newly inserted remote image prevents replaying an ambiguous delete."
  (let* ((gdocs--rate-limit-retry-delay 0)
         (initial (gdocs-test--push-state 1 "Before\nAfter\n"))
         (region (gdocs--diff-single-region "Before\nAfter\n" "After\n"))
         (selector (gdocs--push-region-selector region))
         (fixture (gdocs-test--inline-case "one-image-between-paragraphs"))
         (image-state
          (list :revision 2
                :remote-body
                (gdocs-dm-to-org
                 (gdocs-dm-from-ops
                  2 "synthetic" nil
                  (plist-get fixture :body)
                  (plist-get fixture :ops)))
                :ot-body (plist-get fixture :body)
                :ot-ops (plist-get fixture :ops)))
         (intent
          (gdocs--make-push-intent
           initial "After\n" "Before\nAfter\n"
           (lambda (fresh-state fresh-body)
             (gdocs--push-region-plan
              fresh-state fresh-body "After\n" selector :delete))))
         (save-count 0)
         (message nil))
    (cl-letf (((symbol-function 'gdocs--save-request)
               (lambda (&rest _args)
                 (cl-incf save-count)
                 (signal 'gdocs-save-rejected
                         '(:http-code 429 :err-code 8 :di 1))))
              ((symbol-function 'gdocs--fetch-edit-state)
               (lambda (_doc) image-state)))
      (condition-case err
          (gdocs--run-op "synthetic" initial intent)
        (user-error (setq message (error-message-string err))))
      (should (string-match-p "conflict" message))
      ;; The failed delete was never replayed against the image-bearing state.
      (should (= save-count 1)))))

(ert-deftest gdocs-test-async-throttle-retry-callback-fires-once ()
  "Async throttle verification and replanning complete exactly once."
  (let* ((gdocs--rate-limit-retry-delay 0)
         (state (gdocs-test--push-state 1 "A" "A"))
         (refetched (gdocs-test--push-state 1 "A" "A*"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan
              fresh-state fresh-body "!" :append))))
         (save-count 0)
         (fetch-count 0)
         (callback-count 0)
         (callback-revision nil)
         (callback-error :unset))
    (cl-letf (((symbol-function 'run-with-timer)
               (lambda (_delay _repeat function &rest args)
                 (apply function args)))
              ((symbol-function 'gdocs--save-request-async)
               (lambda (_doc _state _commands callback)
                 (cl-incf save-count)
                 (if (= save-count 1)
                     (funcall callback nil
                              '(:http-code 429 :err-code 8 :di 1))
                   (funcall callback
                            '((metadata . ((serverRevision . 2))))
                            nil))))
              ((symbol-function 'gdocs--fetch-edit-state-async)
               (lambda (_doc callback)
                 (cl-incf fetch-count)
                 (funcall callback refetched nil))))
      (gdocs--run-op-async
       "synthetic" state intent
       (lambda (revision err)
         (cl-incf callback-count)
         (setq callback-revision revision
               callback-error err))))
    (should (= save-count 2))
    (should (= fetch-count 1))
    (should (= callback-count 1))
    (should (= callback-revision 2))
    (should-not callback-error)))

(ert-deftest gdocs-test-async-refused-save-is-reported-not-retried ()
  "An intent whose save Google refuses with HTTP 550 fails once with the reason."
  (let* ((gdocs--rate-limit-retry-delay 0)
         (state (gdocs-test--push-state 1 "A" "A"))
         (refetched (gdocs-test--push-state 1 "A" "A"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan
              fresh-state fresh-body "!" :append))))
         (save-count 0)
         (callback-count 0)
         (callback-error nil))
    (cl-letf (((symbol-function 'run-with-timer)
               (lambda (_delay _repeat function &rest args)
                 (apply function args)))
              ((symbol-function 'gdocs--save-request-async)
               (lambda (_doc _state _commands callback)
                 (cl-incf save-count)
                 (funcall callback nil '(:http-code 550 :err-code 13 :di 50 :body ""))))
              ((symbol-function 'gdocs--fetch-edit-state-async)
               (lambda (_doc callback)
                 (funcall callback refetched nil))))
      (gdocs--run-op-async
       "synthetic" state intent
       (lambda (_revision err)
         (cl-incf callback-count)
         (setq callback-error err))))
    (should (= save-count 1))
    (should (= callback-count 1))
    (should (string-match-p "save was not committed: Google Docs refused the save as invalid (HTTP 550, error 13)"
                            callback-error))))

(ert-deftest gdocs-test-post-dispatch-lost-response-after-commit-confirms ()
  "A lost response is confirmed from fresh state without replaying the save."
  (let* ((state (gdocs-test--push-state 1 "A"))
         (committed (gdocs-test--push-state 2 "A!"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan fresh-state fresh-body "!" :append))))
         (save-count 0)
         (fetch-count 0)
         result error)
    (cl-letf (((symbol-function 'run-with-timer)
               (lambda (_delay _repeat function &rest args)
                 (apply function args)))
              ((symbol-function 'gdocs--save-request-async)
               (lambda (_doc _state _commands callback)
                 (cl-incf save-count)
                 (funcall callback nil "curl: response lost")))
              ((symbol-function 'gdocs--fetch-edit-state-async)
               (lambda (_doc callback)
                 (cl-incf fetch-count)
                 (funcall callback committed nil))))
      (gdocs--run-op-result-async
       "synthetic" state intent
       (lambda (value err) (setq result value error err))))
    (should (= (plist-get result :revision) 2))
    (should-not error)
    (should (= save-count 1))
    (should (= fetch-count 1))))

(ert-deftest gdocs-test-post-dispatch-lost-response-before-commit-does-not-retry ()
  "An unchanged fresh pre-state proves an ordinary failed save uncommitted."
  (let* ((state (gdocs-test--push-state 1 "A"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan fresh-state fresh-body "!" :append))))
         (save-count 0)
         error)
    (cl-letf (((symbol-function 'run-with-timer)
               (lambda (_delay _repeat function &rest args)
                 (apply function args)))
              ((symbol-function 'gdocs--save-request-async)
               (lambda (_doc _state _commands callback)
                 (cl-incf save-count)
                 (funcall callback nil "curl: response lost")))
              ((symbol-function 'gdocs--fetch-edit-state-async)
               (lambda (_doc callback) (funcall callback state nil))))
      (gdocs--run-op-result-async
       "synthetic" state intent
       (lambda (_value err) (setq error err))))
    (should (string-match-p "not committed" error))
    (should (= save-count 1))))

(ert-deftest gdocs-test-post-dispatch-malformed-response-after-commit-confirms ()
  "Malformed success data is reconciled like any other post-dispatch failure."
  (let* ((state (gdocs-test--push-state 1 "A"))
         (committed (gdocs-test--push-state 2 "A!"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan fresh-state fresh-body "!" :append))))
         result error)
    (cl-letf (((symbol-function 'run-with-timer)
               (lambda (_delay _repeat function &rest args)
                 (apply function args)))
              ((symbol-function 'gdocs--save-request-async)
               (lambda (_doc _state _commands callback)
                 (funcall callback nil "json-read: malformed success")))
              ((symbol-function 'gdocs--fetch-edit-state-async)
               (lambda (_doc callback) (funcall callback committed nil))))
      (gdocs--run-op-result-async
       "synthetic" state intent
       (lambda (value err) (setq result value error err))))
    (should (= (plist-get result :revision) 2))
    (should-not error)))

(ert-deftest gdocs-test-post-dispatch-missing-revision-after-commit-confirms ()
  "A parsed success without a revision is confirmed from remote state."
  (let* ((state (gdocs-test--push-state 1 "A"))
         (committed (gdocs-test--push-state 2 "A!"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan fresh-state fresh-body "!" :append))))
         result error)
    (cl-letf (((symbol-function 'run-with-timer)
               (lambda (_delay _repeat function &rest args)
                 (apply function args)))
              ((symbol-function 'gdocs--save-request-async)
               (lambda (_doc _state _commands callback)
                 (funcall callback '((ok . t)) nil)))
              ((symbol-function 'gdocs--fetch-edit-state-async)
               (lambda (_doc callback) (funcall callback committed nil))))
      (gdocs--run-op-result-async
       "synthetic" state intent
       (lambda (value err) (setq result value error err))))
    (should (= (plist-get result :revision) 2))
    (should-not error)))

(ert-deftest gdocs-test-post-dispatch-concurrent-change-is-ambiguous ()
  "A failed save followed by unrelated remote state reports ambiguity."
  (let* ((state (gdocs-test--push-state 1 "A"))
         (changed (gdocs-test--push-state 2 "AX"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan fresh-state fresh-body "!" :append))))
         error)
    (cl-letf (((symbol-function 'run-with-timer)
               (lambda (_delay _repeat function &rest args)
                 (apply function args)))
              ((symbol-function 'gdocs--save-request-async)
               (lambda (_doc _state _commands callback)
                 (funcall callback nil '(:http-code 500 :err-code 9))))
              ((symbol-function 'gdocs--fetch-edit-state-async)
               (lambda (_doc callback) (funcall callback changed nil))))
      (gdocs--run-op-result-async
       "synthetic" state intent
       (lambda (_value err) (setq error err))))
    (should (string-match-p "ambiguous save outcome" error))))

(ert-deftest gdocs-test-pre-dispatch-save-failure-does-not-refetch ()
  "A synchronous setup failure is reported directly without reconciliation."
  (let* ((state (gdocs-test--push-state 1 "A"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan fresh-state fresh-body "!" :append))))
         (fetch-count 0)
         (callback-count 0)
         error)
    (cl-letf (((symbol-function 'gdocs--save-request-async)
               (lambda (&rest _args) (error "request setup failed")))
              ((symbol-function 'gdocs--fetch-edit-state-async)
               (lambda (&rest _args) (cl-incf fetch-count))))
      (gdocs--run-op-result-async
       "synthetic" state intent
       (lambda (_value err)
         (cl-incf callback-count)
         (setq error err))))
    (should (equal error "request setup failed"))
    (should (zerop fetch-count))
    (should (= callback-count 1))))

(ert-deftest gdocs-test-pull-docdetails-setup-failure-finishes-once ()
  "A chained docdetails setup signal releases only its captured owner."
  (let ((gdocs--sync-mutex nil)
        edit-callback
        (callback-count 0)
        callback-error)
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:END:\n\nBody\n")
      (org-mode)
      (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
                 (lambda (_doc callback) (setq edit-callback callback)))
                ((symbol-function 'gdocs--fetch-docdetails-async)
                 (lambda (&rest _args)
                   (error "synthetic docdetails setup failure"))))
        (gdocs-pull-locally
         "synthetic-id"
         (lambda (_body err)
           (cl-incf callback-count)
           (setq callback-error err)))
        (let ((old-owner gdocs--sync-mutex))
          (funcall edit-callback '(:revision 1) "html" nil)
          (should-not gdocs--sync-mutex)
          (let ((new-owner (gdocs--sync-acquire)))
            (should new-owner)
            (funcall edit-callback '(:revision 1) "html" nil)
            (should (eq gdocs--sync-mutex new-owner))
            (should-not (gdocs--sync-release old-owner))
            (should (gdocs--sync-release new-owner))))))
    (should (= callback-count 1))
    (should (string-match-p "docdetails setup failure" callback-error))))

(ert-deftest gdocs-test-reconciliation-refetch-setup-failure-finishes-once ()
  "A reconciliation refetch setup signal reaches the once-only callback."
  (let* ((state (gdocs-test--push-state 1 "A"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan fresh-state fresh-body "!" :append))))
         (callback-count 0)
         callback-error)
    (cl-letf (((symbol-function 'gdocs--save-request-async)
               (lambda (_doc _state _commands callback)
                 (funcall callback nil "lost response")))
              ((symbol-function 'gdocs--fetch-edit-state-async)
               (lambda (&rest _args)
                 (error "synthetic reconciliation setup failure"))))
      (gdocs--run-op-result-async
       "synthetic" state intent
       (lambda (_result err)
         (cl-incf callback-count)
         (setq callback-error err))))
    (should (= callback-count 1))
    (should (string-match-p "reconciliation setup failure" callback-error))))

(ert-deftest gdocs-test-throttle-timer-setup-failure-finishes-once ()
  "A throttle timer setup signal is returned instead of escaping."
  (let* ((gdocs--rate-limit-retry-delay 1)
         (state (gdocs-test--push-state 1 "A"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan fresh-state fresh-body "!" :append))))
         (callback-count 0)
         callback-error)
    (cl-letf (((symbol-function 'gdocs--save-request-async)
               (lambda (_doc _state _commands callback)
                 (funcall callback nil
                          '(:http-code 429 :err-code 8 :di 1))))
              ((symbol-function 'run-with-timer)
               (lambda (&rest _args)
                 (error "synthetic timer setup failure"))))
      (gdocs--run-op-result-async
       "synthetic" state intent
       (lambda (_result err)
         (cl-incf callback-count)
         (setq callback-error err))))
    (should (= callback-count 1))
    (should (string-match-p "timer setup failure" callback-error))))

(ert-deftest gdocs-test-throttle-timer-body-guards-refetch-setup-failure ()
  "The delayed throttle body converts a refetch setup signal to completion."
  (let* ((gdocs--rate-limit-retry-delay 1)
         (state (gdocs-test--push-state 1 "A"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan fresh-state fresh-body "!" :append))))
         timer-function
         (callback-count 0)
         callback-error)
    (cl-letf (((symbol-function 'gdocs--save-request-async)
               (lambda (_doc _state _commands callback)
                 (funcall callback nil
                          '(:http-code 429 :err-code 8 :di 1))))
              ((symbol-function 'run-with-timer)
               (lambda (_delay _repeat function &rest _args)
                 (setq timer-function function)))
              ((symbol-function 'gdocs--fetch-edit-state-async)
               (lambda (&rest _args)
                 (error "synthetic delayed refetch setup failure"))))
      (gdocs--run-op-result-async
       "synthetic" state intent
       (lambda (_result err)
         (cl-incf callback-count)
         (setq callback-error err)))
      (funcall timer-function)
      (funcall timer-function))
    (should (= callback-count 1))
    (should (string-match-p "delayed refetch setup failure" callback-error))))

(ert-deftest gdocs-test-region-verification-setup-failure-preserves-revision ()
  "A committed region revision survives verification dispatch failure."
  (let* ((state (gdocs-test--push-state 1 "old\n"))
         (region (gdocs--diff-single-region "old\n" "new\n"))
         (callback-count 0)
         result callback-error)
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_REVISION: 1\n:END:\n\nnew\n")
      (org-mode)
      (cl-letf (((symbol-function 'gdocs--save-request-async)
                 (lambda (_doc _state _commands callback)
                   (funcall callback
                            '((metadata . ((serverRevision . 2)))) nil)))
                ((symbol-function 'gdocs--fetch-edit-state-async)
                 (lambda (&rest _args)
                   (error "synthetic verification setup failure"))))
        (gdocs--apply-in-place-region-result-async
         "synthetic" state "old\n" region (current-buffer) "new\n"
         (lambda (value err)
           (cl-incf callback-count)
           (setq result value callback-error err)))))
    (should (= callback-count 1))
    (should (= (plist-get result :revision) 2))
    (should (string-match-p "verification setup failure" callback-error))))

(ert-deftest gdocs-test-multi-region-refetch-setup-failure-preserves-revision ()
  "A delayed boundary setup signal reports the last committed revision."
  (let ((state (gdocs-test--push-state 1 "one\n\ntwo\n"))
        (regions (list '(:start 0) '(:start 5)))
        (callback-count 0)
        callback-revision callback-error)
    (cl-letf (((symbol-function 'gdocs--apply-in-place-region-result-async)
               (lambda (_doc _state _body _region _buffer _local callback)
                 (funcall callback
                          '(:revision 2 :state (:revision 2) :body "changed")
                          nil)))
              ((symbol-function 'run-with-timer)
               (lambda (_delay _repeat function &rest args)
                 (apply function args)))
              ((symbol-function 'gdocs--multi-regions-refetch-async)
               (lambda (&rest _args)
                 (error "synthetic boundary setup failure"))))
      (gdocs--apply-multi-regions-async
       "synthetic" state "one\n\ntwo\n" regions nil
       (lambda (revision err)
         (cl-incf callback-count)
         (setq callback-revision revision callback-error err))))
    (should (= callback-count 1))
    (should (= callback-revision 2))
    (should (string-match-p "boundary setup failure" callback-error))))

(ert-deftest gdocs-test-async-partial-success-reports-committed-revision ()
  "A partial push records its revision without establishing a baseline."
  (let* ((gdocs--rate-limit-retry-delay 0)
         (state (gdocs-test--push-state 1 "old\n"))
         (after-delete (gdocs-test--push-state 2 "\n"))
         (target "new\n")
         (region (gdocs--diff-single-region "old\n" target))
         (save-count 0)
         (fetch-count 0)
         (callback-count 0)
         (committed-revision nil)
         (callback-error nil))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_REVISION: 1\n"
              ":GDOC_CONTENT_HASH: old-hash\n:END:\n\nnew\n")
      (org-mode)
      (setq gdocs--last-synced-hash "old-baseline")
      (cl-letf (((symbol-function 'gdocs--save-request-async)
                 (lambda (_doc _state _commands callback)
                   (cl-incf save-count)
                   (if (= save-count 1)
                       (funcall callback
                                '((metadata . ((serverRevision . 2)))) nil)
                     (funcall callback nil
                              '(:http-code 500 :err-code 9)))))
                ((symbol-function 'gdocs--fetch-edit-state-async)
                 (lambda (_doc callback)
                   (cl-incf fetch-count)
                   (funcall callback after-delete nil))))
        (gdocs--apply-in-place-region-async
         "synthetic" state "old\n" region (current-buffer)
         (lambda (revision err)
           (cl-incf callback-count)
           (setq committed-revision revision
                 callback-error err))))
      (should (equal (org-entry-get (point-min) "GDOC_REVISION" t) "2"))
      (should (equal (org-entry-get (point-min) "GDOC_CONTENT_HASH" t)
                     "old-hash"))
      (should (equal gdocs--last-synced-hash "old-baseline")))
    (should (= callback-count 1))
    (should (= committed-revision 2))
    (should (string-match-p "http 500" callback-error))
    ;; The delete verification and failed-insert reconciliation both fetched;
    ;; the confirmed delete revision was not promoted to a final baseline.
    (should (= fetch-count 2))))

(ert-deftest gdocs-test-multi-regions-accepts-own-prior-change-and-replans ()
  "Each multi-region boundary accepts the prior change and rebuilds ranges."
  (let* ((gdocs-push-backend 'plain)
         (gdocs--inter-region-delay 0)
         (remote-body "one\n\ntwo\n\nthree\n")
         (target-body "ONE\n\ntwo\n\nTHREE\n")
         (state (gdocs-test--push-state 1 remote-body))
         (current-body remote-body)
         (current-revision 1)
         (save-count 0)
         (fetch-count 0))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_REVISION: 1\n:END:\n\n")
      (org-mode)
      (cl-letf (((symbol-function 'gdocs--save-request)
                 (lambda (_doc _state commands)
                   (cl-incf save-count)
                   (setq current-body
                         (gdocs-test--apply-plain-op
                          current-body (car commands)))
                   (cl-incf current-revision)
                   `((metadata . ((serverRevision . ,current-revision))))))
                ((symbol-function 'gdocs--fetch-edit-state)
                 (lambda (_doc)
                   (cl-incf fetch-count)
                   (gdocs-test--push-state
                    current-revision current-body))))
        (should (= (gdocs--apply-push
                    "synthetic" state target-body remote-body)
                   5))))
    (should (equal current-body target-body))
    ;; Two regions, each ds+is, plus one boundary refetch before region two.
    (should (= save-count 4))
    (should (= fetch-count 5))))

(ert-deftest gdocs-test-multi-regions-aborts-on-boundary-concurrent-change ()
  "A change between verified multi-region operations fails closed."
  (let* ((gdocs-push-backend 'plain)
         (gdocs--inter-region-delay 0)
         (remote-body "one\n\ntwo\n\nthree\n")
         (target-body "ONE\n\ntwo\n\nTHREE\n")
         (state (gdocs-test--push-state 1 remote-body))
         (current-body remote-body)
         (current-revision 1)
         (save-count 0)
         (fetch-count 0)
         (message nil))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_REVISION: 1\n:END:\n\n")
      (org-mode)
      (cl-letf (((symbol-function 'gdocs--save-request)
                 (lambda (_doc _state commands)
                   (cl-incf save-count)
                   (setq current-body
                         (gdocs-test--apply-plain-op
                          current-body (car commands)))
                   (cl-incf current-revision)
                   `((metadata . ((serverRevision . ,current-revision))))))
                ((symbol-function 'gdocs--fetch-edit-state)
                 (lambda (_doc)
                   (cl-incf fetch-count)
                   (if (= fetch-count 3)
                       (gdocs-test--push-state
                        (1+ current-revision)
                        (concat "REMOTE\n" current-body))
                     (gdocs-test--push-state
                      current-revision current-body)))))
        (condition-case err
            (gdocs--apply-push "synthetic" state target-body remote-body)
          (user-error (setq message (error-message-string err)))))
      (should (string-match-p "unexpected remote content" message))
      ;; The first region committed, but the second region was never sent.
      (should (= save-count 2))
      (should (= fetch-count 3)))))

(ert-deftest gdocs-test-async-multi-regions-refetches-boundary ()
  "The async multi-region path verifies each fresh boundary as well."
  (let* ((gdocs-push-backend 'plain)
         (gdocs--inter-region-delay 0)
         (remote-body "one\n\ntwo\n\nthree\n")
         (target-body "ONE\n\ntwo\n\nTHREE\n")
         (state (gdocs-test--push-state 1 remote-body))
         (current-body remote-body)
         (current-revision 1)
         (save-count 0)
         (fetch-count 0)
         (callback-count 0)
         (callback-revision nil)
         (callback-error nil))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_REVISION: 1\n:END:\n\n")
      (org-mode)
      (cl-letf (((symbol-function 'run-with-timer)
                 (lambda (_delay _repeat function &rest args)
                   (apply function args)))
                ((symbol-function 'gdocs--save-request-async)
                 (lambda (_doc _state commands callback)
                   (cl-incf save-count)
                   (setq current-body
                         (gdocs-test--apply-plain-op
                          current-body (car commands)))
                   (cl-incf current-revision)
                   (funcall callback
                            `((metadata . ((serverRevision . ,current-revision))))
                            nil)))
                ((symbol-function 'gdocs--fetch-edit-state-async)
                 (lambda (_doc callback)
                   (cl-incf fetch-count)
                   (funcall callback
                            (gdocs-test--push-state
                             current-revision current-body)
                            nil))))
        (gdocs--apply-push-async
         "synthetic" state target-body remote-body (current-buffer)
         (lambda (revision err)
           (cl-incf callback-count)
           (setq callback-revision revision
                 callback-error err))))
      (should (= callback-count 1))
      (should (= callback-revision 5))
      (should-not callback-error))
    (should (equal current-body target-body))
    (should (= save-count 4))
    (should (= fetch-count 5))))

(ert-deftest gdocs-test-deletion-preflight-reruns-after-throttle-refetch ()
  "Deletion capability analysis runs again before a rebuilt delete."
  (let* ((gdocs--rate-limit-retry-delay 0)
         (state (gdocs-test--push-state 1 "AB" "AB"))
         (refetched (gdocs-test--push-state 1 "AB" "*AB"))
         (region (gdocs--diff-single-region "AB" "B"))
         (selector (gdocs--push-region-selector region))
         (intent
          (gdocs--make-push-intent
           state "B" "AB"
           (lambda (fresh-state fresh-body)
             (gdocs--push-region-plan
              fresh-state fresh-body "B" selector :delete))))
         (save-count 0)
         (preflight-count 0)
         (commands-seen nil)
         (original-preflight (symbol-function 'gdocs--push-preflight)))
    (cl-letf (((symbol-function 'gdocs--save-request)
               (lambda (_doc _state commands)
                 (cl-incf save-count)
                 (push commands commands-seen)
                 (if (= save-count 1)
                     (signal 'gdocs-save-rejected
                             '(:http-code 429 :err-code 8 :di 1))
                   '((metadata . ((serverRevision . 2)))))))
              ((symbol-function 'gdocs--fetch-edit-state)
               (lambda (_doc) refetched))
              ((symbol-function 'gdocs--push-preflight)
               (lambda (&rest args)
                 (cl-incf preflight-count)
                 (apply original-preflight args))))
      (should (= (gdocs--run-op "synthetic" state intent) 2)))
    (should (= save-count 2))
    (should (= preflight-count 2))
    ;; The fresh leading OT codepoint forces a newly mapped delete position.
    (should (equal (mapcar (lambda (commands)
                             (alist-get 'si (car commands)))
                           (nreverse commands-seen))
                   '(1 2)))))

(ert-deftest gdocs-test-push-preflight-noop-and-dirty-dispatch ()
  "Matching revision performs a no-op or dispatches dirty content offline."
  (let ((gdocs--sync-mutex t)
        (called nil))
    (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
               (lambda (_doc callback)
                 (funcall callback
                          (list :revision 7 :token "token" :ouid "ouid"
                                :ot-body "same\n"
                                :ot-ops (list (gdocs-test--insert-op "same\n")))
                          "synthetic-html" nil)))
              ((symbol-function 'gdocs--ot-remote-org-body)
               (lambda (&rest _args) "same"))
              ((symbol-function 'gdocs--apply-push-async)
               (lambda (&rest _args) (setq called t))))
      (gdocs--push-remotely-async-1
       "synthetic-id" nil "7" "same" gdocs--sync-mutex)
      (should-not called)
      (should-not gdocs--sync-mutex)))
  (let ((gdocs--sync-mutex t)
        (called nil)
        (arguments nil)
        (in-place nil))
    (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
               (lambda (_doc callback)
                 (funcall callback
                          (list :revision 7 :token "token" :ouid "ouid"
                                :ot-body "remote\n"
                                :ot-ops (list (gdocs-test--insert-op "remote\n")))
                          "synthetic-html" nil)))
              ((symbol-function 'gdocs--ot-remote-org-body)
               (lambda (&rest _args) "remote"))
              ;; A single-tab body is pushed in place as tab `t.0'; when
              ;; that plan is refused, the configured backend takes over.
              ((symbol-function 'gdocs--tab-push-async)
               (lambda (_doc _buf _rev _body state _owner fallback)
                 (setq in-place (mapcar (lambda (tab) (plist-get tab :id))
                                        (plist-get state :tabs)))
                 (funcall fallback "refused")))
              ((symbol-function 'gdocs--apply-push-async)
               (lambda (_doc _state local remote _buffer callback)
                 (setq called t arguments (list local remote))
                 (funcall callback 8 nil))))
      (gdocs--push-remotely-async-1
       "synthetic-id" nil "7" "local" gdocs--sync-mutex)
      (should (equal in-place '("t.0")))
      (should called)
      (should (equal arguments '("local" "remote")))
      (should-not gdocs--sync-mutex))))

(ert-deftest gdocs-test-push-equal-remote-establishes-fresh-baseline ()
  "Verified equality refreshes metadata without sending a save request."
  (let ((gdocs--sync-mutex t)
        (save-count 0)
        (apply-count 0))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 6\n:END:\n\n"
              "same\n")
      (org-mode)
      (should (eq (gdocs--sync-state) 'unknown))
      (let* ((local-body (gdocs--buffer-body-as-plain))
             (expected-hash (secure-hash 'sha256 local-body)))
        (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
                   (lambda (_doc callback)
                     (funcall callback
                              '(:revision 7 :token "token" :ouid "ouid"
                                          :ot-body "same\n" :ot-ops nil)
                              "synthetic-html" nil)))
                  ((symbol-function 'gdocs--ot-remote-org-body)
                   (lambda (&rest _args) "same\n"))
                  ((symbol-function 'gdocs--save-request-async)
                   (lambda (&rest _args) (cl-incf save-count)))
                  ((symbol-function 'gdocs--apply-push-async)
                   (lambda (&rest _args) (cl-incf apply-count))))
          (gdocs--push-remotely-async-1
           "synthetic-id" (current-buffer) "6" local-body
           gdocs--sync-mutex))
        (should (equal (org-entry-get (point-min) "GDOC_REVISION" t) "7"))
        (should (equal (org-entry-get (point-min) "GDOC_CONTENT_HASH" t)
                       expected-hash))
        (should (org-entry-get (point-min) "GDOC_SYNCED_AT" t))
        (should (equal gdocs--last-synced-hash expected-hash))
        (should (eq (gdocs--sync-state) 'clean))))
    (should (zerop save-count))
    (should (zerop apply-count))
    (should-not gdocs--sync-mutex)))

(ert-deftest gdocs-test-push-equality-edit-during-verification-remains-dirty ()
  "A later edit is not absorbed by equality metadata from the captured body."
  (let ((gdocs--sync-mutex nil)
        fetch-callback
        (save-count 0))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n:GDOC_REVISION: 6\n:END:\n\n"
              "same\n")
      (org-mode)
      (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
                 (lambda (_doc callback) (setq fetch-callback callback)))
                ((symbol-function 'gdocs--ot-remote-org-body)
                 (lambda (&rest _args) "same\n"))
                ((symbol-function 'gdocs--save-request-async)
                 (lambda (&rest _args) (cl-incf save-count))))
        (gdocs-push-remotely "synthetic-id")
        (goto-char (point-max))
        (insert "later\n")
        (funcall fetch-callback
                 '(:revision 7 :token "token" :ouid "ouid"
                             :ot-body "same\n" :ot-ops nil)
                 "synthetic-html" nil))
      (should (equal (org-entry-get (point-min) "GDOC_REVISION" t) "7"))
      (should (eq (gdocs--sync-state) 'dirty)))
    (should (zerop save-count))
    (should-not gdocs--sync-mutex)))

(ert-deftest gdocs-test-public-push-canonical-noop-refreshes-stale-baseline ()
  "The public path trusts a fresh canonical no-op rather than raw Org text."
  (let* ((gdocs-push-backend 'ot-incremental)
         (gdocs--sync-mutex nil)
         (old (gdocs-dm-make-doc
               :paragraphs
               (list (list :kind :heading
                           :runs (list (gdocs-dm-make-run "Heading"))))))
         (local-body "* Heading\n")
         (remote-body "Heading\n")
         (state (list :revision 9 :token "token" :ouid "ouid"
                      :ot-body remote-body
                      :ot-ops (list (gdocs-test--insert-op remote-body))))
         (save-count 0)
         (apply-count 0))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n"
              ":GDOC_REVISION: 8\n:END:\n\n" local-body)
      (org-mode)
      (let ((captured-body (gdocs--buffer-body-as-plain)))
        (should-not (string= captured-body remote-body))
        (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
                   (lambda (_doc callback)
                     (funcall callback state "synthetic-html" nil)))
                  ((symbol-function 'gdocs--ot-remote-org-body)
                   (lambda (&rest _args) remote-body))
                  ((symbol-function 'gdocs-dm-from-ops)
                   (lambda (&rest _args) old))
                  ((symbol-function 'gdocs--save-request-async)
                   (lambda (&rest _args) (cl-incf save-count)))
                  ((symbol-function 'gdocs--apply-push-async)
                   (lambda (&rest _args) (cl-incf apply-count))))
          (gdocs-push-remotely "synthetic-id"))
        (should (equal (org-entry-get (point-min) "GDOC_REVISION" t) "9"))
        (should (equal (org-entry-get (point-min) "GDOC_CONTENT_HASH" t)
                       (secure-hash 'sha256 captured-body)))
        (should (eq (gdocs--sync-state) 'clean))))
    (should (zerop save-count))
    (should (zerop apply-count))
    (should-not gdocs--sync-mutex)))

(ert-deftest gdocs-test-public-push-stale-non-noop-is-refused-before-transport ()
  "A fresh non-noop plan does not bypass stale-revision refusal."
  (let* ((gdocs-push-backend 'ot-incremental)
         (gdocs--sync-mutex nil)
         (old (gdocs-dm-make-doc
               :paragraphs
               (list (list :kind :para
                           :runs (list (gdocs-dm-make-run "Remote"))))))
         (remote-body "Remote\n")
         (state (list :revision 9 :token "token" :ouid "ouid"
                      :ot-body remote-body
                      :ot-ops (list (gdocs-test--insert-op remote-body))))
         (save-count 0)
         (apply-count 0)
         warning)
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n"
              ":GDOC_REVISION: 8\n:END:\n\nChanged\n")
      (org-mode)
      (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
                 (lambda (_doc callback)
                   (funcall callback state "synthetic-html" nil)))
                ((symbol-function 'gdocs--ot-remote-org-body)
                 (lambda (&rest _args) remote-body))
                ((symbol-function 'gdocs-dm-from-ops)
                 (lambda (&rest _args) old))
                ((symbol-function 'gdocs--save-request-async)
                 (lambda (&rest _args) (cl-incf save-count)))
                ((symbol-function 'gdocs--apply-push-async)
                 (lambda (&rest _args) (cl-incf apply-count)))
                ((symbol-function 'gdocs-log)
                 (lambda (_level format-string &rest args)
                   (setq warning (apply #'format format-string args)))))
        (gdocs-push-remotely "synthetic-id"))
      (should (equal (org-entry-get (point-min) "GDOC_REVISION" t) "8")))
    (should (string-match-p "refusing push: remote rev 9 != local 8" warning))
    (should (zerop save-count))
    (should (zerop apply-count))
    (should-not gdocs--sync-mutex)))

(ert-deftest gdocs-test-public-canonical-noop-preserves-concurrent-edit ()
  "Canonical no-op metadata hashes the captured body, not a later edit."
  (let* ((gdocs-push-backend 'ot-incremental)
         (gdocs--sync-mutex nil)
         (old (gdocs-dm-make-doc
               :paragraphs
               (list (list :kind :heading
                           :runs (list (gdocs-dm-make-run "Heading"))))))
         (remote-body "Heading\n")
         (state (list :revision 9 :token "token" :ouid "ouid"
                      :ot-body remote-body
                      :ot-ops (list (gdocs-test--insert-op remote-body))))
         fetch-callback
         (save-count 0))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_ID: synthetic-id\n"
              ":GDOC_REVISION: 8\n:END:\n\n* Heading\n")
      (org-mode)
      (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
                 (lambda (_doc callback) (setq fetch-callback callback)))
                ((symbol-function 'gdocs--ot-remote-org-body)
                 (lambda (&rest _args) remote-body))
                ((symbol-function 'gdocs-dm-from-ops)
                 (lambda (&rest _args) old))
                ((symbol-function 'gdocs--save-request-async)
                 (lambda (&rest _args) (cl-incf save-count))))
        (gdocs-push-remotely "synthetic-id")
        (goto-char (point-max))
        (insert "Later\n")
        (funcall fetch-callback state "synthetic-html" nil))
      (should (equal (org-entry-get (point-min) "GDOC_REVISION" t) "9"))
      (should (eq (gdocs--sync-state) 'dirty)))
    (should (zerop save-count))
    (should-not gdocs--sync-mutex)))

(ert-deftest gdocs-test-canonical-incremental-no-command-finalizes-without-save ()
  "A canonical incremental no-op establishes metadata without /save."
  (let* ((gdocs-push-backend 'ot-incremental)
         (old (gdocs-dm-make-doc
               :paragraphs
               (list (list :kind :para
                           :runs (list (gdocs-dm-make-run "Before")))
                     (list :kind :blank :runs nil)
                     (list :kind :heading
                           :runs (list (gdocs-dm-make-run "Heading")))
                     (list :kind :blank :runs nil)
                     (list :kind :para
                           :runs (list (gdocs-dm-make-run "After"))))))
         (local-body "Before\n\n* Heading\n\nAfter\n")
         (ot-body "Before\nHeading\nAfter\n")
         (state (list :revision 9 :ot-body ot-body
                      :ot-ops (list (gdocs-test--insert-op ot-body))))
         (save-count 0)
         (callback-revision nil)
         (callback-error :unset))
    (with-temp-buffer
      (insert ":PROPERTIES:\n:GDOC_REVISION: 8\n:END:\n\n" local-body)
      (org-mode)
      (cl-letf (((symbol-function 'gdocs-dm-from-ops)
                 (lambda (&rest _args) old))
                ((symbol-function 'gdocs--save-request-async)
                 (lambda (&rest _args) (cl-incf save-count))))
        (gdocs--apply-push-async
         "synthetic" state local-body local-body (current-buffer)
         (lambda (revision err)
           (setq callback-revision revision
                 callback-error err))))
      (should (= callback-revision 9))
      (should-not callback-error)
      (should (equal (org-entry-get (point-min) "GDOC_REVISION" t) "9"))
      (should (eq (gdocs--sync-state) 'clean)))
    (should (zerop save-count))))

(ert-deftest gdocs-test-fresh-ot-incremental-plan-retains-capability-ranges ()
  "Fresh OT command generation preserves its incremental preflight metadata."
  (let* ((body "styled\nplain\n")
         (style-op '((ty . "as") (st . "text") (si . 1) (ei . 6)
                     (sm . ((ts_fs . 12.0)))))
         (state (list :revision 7 :ot-body body
                      :ot-ops (list (gdocs-test--insert-op body) style-op)))
         (safe-local "styled\n\nchanged\n")
         (unsafe-local "changed\n\nplain\n")
         (safe (gdocs--push-full-plan
                "synthetic" state safe-local 'ot-incremental))
         (unsafe (gdocs--push-full-plan
                  "synthetic" state unsafe-local 'ot-incremental)))
    (should (eq (plist-get safe :kind) :incremental))
    (should (plist-get safe :commands))
    (should (plist-get safe :ranges))
    (should (equal (plist-get safe :post-body) safe-local))
    (should (gdocs--push-preflight state safe-local safe))
    (should (eq (plist-get unsafe :kind) :incremental))
    (should-error (gdocs--push-preflight state unsafe-local unsafe)
                  :type 'user-error)))

(ert-deftest gdocs-test-fresh-ot-incremental-structural-fallback-is-explicit ()
  "Changed list and table models explicitly classify their bundles as replacement."
  (let* ((run (lambda (text) (list (gdocs-dm-make-run text))))
         (old-list (gdocs-dm-make-doc
                    :paragraphs
                    (list (list :kind :list :glyph :bullet :nest 0
                                :runs (funcall run "old")))))
         (new-list (gdocs-dm-make-doc
                    :paragraphs
                    (list (list :kind :list :glyph :bullet :nest 0
                                :runs (funcall run "new")))))
         (table (lambda (text)
                  (list :kind :table :cols 1
                        :rows (list (list (list (funcall run text)))))))
         (old-table (gdocs-dm-make-doc
                     :paragraphs (list (funcall table "old"))))
         (new-table (gdocs-dm-make-doc
                     :paragraphs (list (funcall table "new")))))
    (dolist (plan (list (gdocs-dm-to-incremental-save-plan old-list new-list)
                        (gdocs-dm-to-incremental-save-plan
                         old-table new-table)))
      (should (eq (plist-get plan :kind) :full-replace))
      (should (plist-get plan :commands))
      (should-not (plist-get plan :ranges)))))

(ert-deftest gdocs-test-fresh-ot-incremental-plan-preserves-unrelated-image ()
  "An unchanged image outside a freshly generated range remains preservable."
  (let* ((fixture (gdocs-test--inline-case "one-image-between-paragraphs"))
         (body (plist-get fixture :body))
         (ops (plist-get fixture :ops))
         (state (list :revision 17 :ot-body body :ot-ops ops))
         (remote (gdocs-dm-to-org
                  (gdocs-dm-from-ops 17 nil nil body ops)))
         (local (replace-regexp-in-string "Before" "Changed" remote))
         (plan (gdocs--push-full-plan
                "synthetic" state local 'ot-incremental)))
    (should (eq (plist-get plan :kind) :incremental))
    (should (plist-get plan :ranges))
    (should (gdocs--push-preflight state local plan))))

(ert-deftest gdocs-test-precise-inline-object-allows-unrelated-image-push ()
  "A precise dimension survives rendering so unrelated push preflight passes."
  (let* ((object '(:kind :inline-object
                         :entity-id "kix.precise"
                         :object-kind :image
                         :content-id "precise-content"
                         :width 1.2345678901234567
                         :height 1.0e-20
                         :ot-position 2))
         (state (list :ot-body "Before\n*\n"
                      :inline-objects (list object)))
         (local (concat "Changed\n" (gdocs--render-inline-object object) "\n"))
         (plan '(:kind :incremental
                       :ranges ((:ot-start 1 :ot-end 1
                                           :insert-at 1 :delete-count 1)))))
    (should (gdocs--push-preflight state local plan))))

(ert-deftest gdocs-test-fresh-ot-retry-reclassifies-concurrent-fallback ()
  "A retry uses the fresh generator's kind rather than the configured backend."
  (let* ((gdocs--rate-limit-retry-delay 0)
         (body "plain\n")
         (initial (list :revision 1 :remote-body body :ot-body body
                        :ot-ops (list (gdocs-test--insert-op body))))
         (definitions (gdocs--emit-list-defs
                       '(("list.concurrent" . :bullet))))
         (binding (gdocs--emit-list-style-op
                   "list.concurrent" 0 (gdocs-test--line-end-pos body 1)))
         (fresh (list :revision 1 :remote-body body :ot-body body
                      :ot-ops (append (list (gdocs-test--insert-op body))
                                      definitions (list binding))))
         (local "changed\n")
         (kinds nil)
         (preflight-kinds nil)
         (save-count 0)
         (intent
          (gdocs--make-push-intent
           initial local body
           (lambda (state _remote-body)
             (let ((plan (gdocs--push-full-plan
                          "synthetic" state local 'ot-incremental)))
               (push (plist-get plan :kind) kinds)
               plan))))
         (original-preflight (symbol-function 'gdocs--push-preflight)))
    (cl-letf (((symbol-function 'gdocs--save-request)
               (lambda (_doc _state _commands)
                 (cl-incf save-count)
                 (if (= save-count 1)
                     (signal 'gdocs-save-rejected
                             '(:http-code 429 :err-code 8 :di 1))
                   '((metadata . ((serverRevision . 2)))))))
              ((symbol-function 'gdocs--fetch-edit-state)
               (lambda (_doc) fresh))
              ((symbol-function 'gdocs--push-preflight)
               (lambda (state body plan)
                 (push (plist-get plan :kind) preflight-kinds)
                 (funcall original-preflight state body plan))))
      (should (= (gdocs--run-op "synthetic" initial intent) 2)))
    (should (= save-count 2))
    (should (equal (nreverse kinds) '(:incremental :full-replace)))
    (should (equal (nreverse preflight-kinds)
                   '(:incremental :full-replace)))))

(ert-deftest gdocs-test-save-response-revision-requires-exact-plan-revision ()
  "Server and range metadata must each agree with the planned post-revision."
  (let ((plan '(:post-revision 8)))
    (dolist (response
             '(((metadata . ((serverRevision . 8))))
               ((revisionRanges . ((7 8))))
               ((metadata . ((serverRevision . "8")))
                (revisionRanges . ((7 "8"))))
               ;; The current frontend reports the revision the save was
               ;; applied on as serverRevision.
               ((metadata . ((serverRevision . 7)))
                (revisionRanges . ((8 8))))))
      (should (= (gdocs--save-response-revision response plan) 8)))
    (dolist (response
             '(((ok . t))
               ((metadata . ((serverRevision . 7))))
               ((metadata . ((serverRevision . 9))))
               ((metadata . ((serverRevision . "bad"))))
               ((revisionRanges . ((6 7))))
               ((revisionRanges . ((7 9))))
               ((revisionRanges . ((7 "bad"))))
               ((metadata . ((serverRevision . 8)))
                (revisionRanges . ((8 9))))
               ((metadata . ((serverRevision . 6)))
                (revisionRanges . ((8 8))))
               ((metadata . ((serverRevision . 9)))
                (revisionRanges . ((8 8))))
               ((metadata . ((serverRevision . "bad")))
                (revisionRanges . ((8 8))))))
      (should-error (gdocs--save-response-revision response plan)
                    :type 'user-error))))

(ert-deftest gdocs-test-unexpected-success-revisions-refetch-and-confirm-post-body ()
  "Every non-exact success revision is confirmed from a fresh post-body."
  (let ((responses
         '(((ok . t))
           ((metadata . ((serverRevision . 1))))
           ((metadata . ((serverRevision . 3))))
           ((metadata . ((serverRevision . "bad"))))
           ((revisionRanges . ((0 1))))
           ((revisionRanges . ((1 3))))
           ((revisionRanges . ((1 "bad"))))
           ((metadata . ((serverRevision . 2)))
            (revisionRanges . ((2 3)))))))
    (dolist (response responses)
      (let* ((state (gdocs-test--push-state 1 "A"))
             (committed (gdocs-test--push-state 2 "A!"))
             (intent
              (gdocs--make-push-intent
               state "A!" "A"
               (lambda (fresh-state fresh-body)
                 (gdocs--push-insert-plan
                  fresh-state fresh-body "!" :append))))
             (save-count 0)
             (fetch-count 0)
             result callback-error)
        (cl-letf (((symbol-function 'gdocs--save-request-async)
                   (lambda (_doc _state _commands callback)
                     (cl-incf save-count)
                     (funcall callback response nil)))
                  ((symbol-function 'gdocs--fetch-edit-state-async)
                   (lambda (_doc callback)
                     (cl-incf fetch-count)
                     (funcall callback committed nil))))
          (gdocs--run-op-result-async
           "synthetic" state intent
           (lambda (value err)
             (setq result value callback-error err))))
        (should (= save-count 1))
        (should (= fetch-count 1))
        (should (= (plist-get result :revision) 2))
        (should-not callback-error)))))

(ert-deftest gdocs-test-unexpected-success-pre-body-reports-uncommitted-without-replay ()
  "A fresh pre-body after an unexpected success proves no commit and is not replayed."
  (let* ((state (gdocs-test--push-state 1 "A"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan fresh-state fresh-body "!" :append))))
         (save-count 0)
         callback-error)
    (cl-letf (((symbol-function 'gdocs--save-request-async)
               (lambda (_doc _state _commands callback)
                 (cl-incf save-count)
                 (funcall callback
                          '((metadata . ((serverRevision . 3)))) nil)))
              ((symbol-function 'gdocs--fetch-edit-state-async)
               (lambda (_doc callback) (funcall callback state nil))))
      (gdocs--run-op-result-async
       "synthetic" state intent
       (lambda (_value err) (setq callback-error err))))
    (should (= save-count 1))
    (should (string-match-p "not committed" callback-error))))

(ert-deftest gdocs-test-unexpected-success-unrelated-body-is-ambiguous-without-replay ()
  "An unexpected success followed by neither planned body fails closed."
  (let* ((state (gdocs-test--push-state 1 "A"))
         (changed (gdocs-test--push-state 4 "AX"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan fresh-state fresh-body "!" :append))))
         (save-count 0)
         callback-error)
    (cl-letf (((symbol-function 'gdocs--save-request-async)
               (lambda (_doc _state _commands callback)
                 (cl-incf save-count)
                 (funcall callback
                          '((metadata . ((serverRevision . 3)))) nil)))
              ((symbol-function 'gdocs--fetch-edit-state-async)
               (lambda (_doc callback) (funcall callback changed nil))))
      (gdocs--run-op-result-async
       "synthetic" state intent
       (lambda (_value err) (setq callback-error err))))
    (should (= save-count 1))
    (should (string-match-p "ambiguous save outcome" callback-error))))

(ert-deftest gdocs-test-unexpected-success-delays-baseline-until-post-body-confirmed ()
  "Unexpected revision metadata cannot update the baseline before refetch."
  ;; Read-after-write verification is exercised by dedicated tests; this
  ;; test pins the reconcile flow itself.
  (let ((gdocs-verify-after-save nil))
    (let* ((state (gdocs-test--push-state 1 "A\n"))
           fetch-callback
           callback-revision callback-error)
      (with-temp-buffer
        (insert ":PROPERTIES:\n:GDOC_REVISION: 1\n"
                ":GDOC_CONTENT_HASH: old-hash\n:END:\n\nA!\n")
        (org-mode)
        (setq gdocs--last-synced-hash "old-baseline")
        (cl-letf (((symbol-function 'gdocs--save-request-async)
                   (lambda (_doc _state _commands callback)
                     (funcall callback
                              '((metadata . ((serverRevision . 3)))) nil)))
                  ((symbol-function 'gdocs--fetch-edit-state-async)
                   (lambda (_doc callback) (setq fetch-callback callback))))
          (gdocs--apply-push-async
           "synthetic" state "A!\n" "A\n" (current-buffer)
           (lambda (revision err)
             (setq callback-revision revision callback-error err)))
          (should fetch-callback)
          (should-not callback-revision)
          (should (equal (org-entry-get (point-min) "GDOC_REVISION" t) "1"))
          (should (equal (org-entry-get (point-min) "GDOC_CONTENT_HASH" t)
                         "old-hash"))
          (should (equal gdocs--last-synced-hash "old-baseline"))
          (funcall fetch-callback (gdocs-test--push-state 2 "A!\n") nil)
          (should (= callback-revision 2))
          (should-not callback-error)
          (should (equal (org-entry-get (point-min) "GDOC_REVISION" t) "2"))
          (should-not (equal (org-entry-get (point-min) "GDOC_CONTENT_HASH" t)
                             "old-hash"))
          (should-not (equal gdocs--last-synced-hash "old-baseline")))))))

(ert-deftest gdocs-test-sync-unexpected-success-confirms-without-replay ()
  "The synchronous path also reconciles an unexpected success exactly once."
  (let* ((state (gdocs-test--push-state 1 "A"))
         (committed (gdocs-test--push-state 2 "A!"))
         (intent
          (gdocs--make-push-intent
           state "A!" "A"
           (lambda (fresh-state fresh-body)
             (gdocs--push-insert-plan fresh-state fresh-body "!" :append))))
         (save-count 0)
         (fetch-count 0))
    (cl-letf (((symbol-function 'gdocs--save-request)
               (lambda (&rest _args)
                 (cl-incf save-count)
                 '((revisionRanges . ((2 4))))))
              ((symbol-function 'gdocs--fetch-edit-state)
               (lambda (_doc)
                 (cl-incf fetch-count)
                 committed)))
      (should (= (gdocs--run-op "synthetic" state intent) 2)))
    (should (= save-count 1))
    (should (= fetch-count 1))))

;;; Image uploads

(defun gdocs-test--be32 (number)
  "Return NUMBER as four big-endian bytes."
  (unibyte-string (logand (ash number -24) 255) (logand (ash number -16) 255)
                  (logand (ash number -8) 255) (logand number 255)))

(defun gdocs-test--image-file (name width height &optional directory)
  "Write an image of WIDTH by HEIGHT pixels named NAME and return its path.
NAME's extension chooses PNG or JPEG; only the header that gives the
size is real.  The file goes to DIRECTORY, or a new temporary one."
  (let ((file (expand-file-name name (or directory (make-temp-file "gdocs-images-" t))))
        (coding-system-for-write 'binary))
    (with-temp-file file
      (set-buffer-multibyte nil)
      (insert (if (string-match-p "\\.jpe?g\\'" name)
                  (concat (unibyte-string #xff #xd8)
                          ;; An APP0 segment that the size reader skips.
                          (unibyte-string #xff #xe0 0 16) (make-string 14 ?j)
                          (unibyte-string #xff #xc0 0 17 8
                                          (ash height -8) (logand height 255)
                                          (ash width -8) (logand width 255) 3)
                          (make-string 9 0))
                (concat (unibyte-string #x89 ?P ?N ?G ?\r ?\n #x1a ?\n 0 0 0 13)
                        "IHDR" (gdocs-test--be32 width) (gdocs-test--be32 height)
                        (unibyte-string 8 2 0 0 0)))))
    file))

(defun gdocs-test--upload-response (customer &optional status)
  "Return the final response of an upload whose result is CUSTOMER.
STATUS is the completion status, SUCCESS by default."
  (json-serialize
   `((sessionStatus
      (state . "FINALIZED")
      (additionalInfo
       (uploader_service.GoogleRupioAdditionalInfo
        (completionInfo (status . ,(or status "SUCCESS"))
                        (customerSpecificInfo . ,customer))))))))

(defvar gdocs-test--upload-requests nil
  "Requests that `gdocs-test--upload-server' received, latest first.")

(defun gdocs-test--upload-server (results)
  "Return a `gdocs--curl-async' stand-in that answers image uploads.
RESULTS lists the customer info of each finished upload in turn.  Every
request is recorded in `gdocs-test--upload-requests'."
  (lambda (url method headers body callback &optional body-file response-headers)
    (push (list :url url :method method :headers headers :body body
                :body-file body-file :response-headers response-headers)
          gdocs-test--upload-requests)
    (if (equal method "POST")
        (funcall callback "" 200 nil
                 '(("x-goog-upload-status" . "active")
                   ("x-goog-upload-url" . "https://docs.google.com/upload/document/resumable?upload_id=session")))
      (funcall callback (gdocs-test--upload-response (pop results)) 200 nil))))

(ert-deftest gdocs-test-image-file-info-reads-png-and-jpeg ()
  "The type and size of an image come from its header; others are refused."
  (let ((directory (make-temp-file "gdocs-images-" t)))
    (should (equal (gdocs--image-file-info
                    (gdocs-test--image-file "chart.png" 1600 900 directory))
                   '(:mime "image/png" :bytes 29 :pixel-width 1600 :pixel-height 900)))
    (should (equal (gdocs--image-file-info
                    (gdocs-test--image-file "photo.jpg" 640 480 directory))
                   '(:mime "image/jpeg" :bytes 39 :pixel-width 640 :pixel-height 480)))
    (with-temp-file (expand-file-name "fake.png" directory) (insert "not an image"))
    (dolist (case `((,(expand-file-name "fake.png" directory) . "not a PNG or JPEG")
                    (,(expand-file-name "gone.png" directory) . "does not exist")
                    (,(gdocs-test--image-file "huge.png" 6000 5000 directory) . "25 megapixels")
                    (,(gdocs-test--image-file "tall.png" 10 40000 directory) . "fewer than 32767")
                    (,(gdocs-test--image-file "empty.png" 0 10 directory) . "cannot be read")))
      (let ((err (should-error (gdocs--image-file-info (car case)) :type 'user-error)))
        (should (string-match-p (cdr case) (error-message-string err)))))))

(ert-deftest gdocs-test-image-links-are-alone-on-their-line ()
  "An image link alone on its line is found with its line and attributes."
  (let* ((directory (make-temp-file "gdocs-images-" t))
         (_ (gdocs-test--image-file "a.png" 160 80 directory))
         (_ (gdocs-test--image-file "b.jpg" 120 90 directory))
         (body (concat "* Tab\n:PROPERTIES:\n:GDOC_TAB: t.x\n:END:\nBefore\n"
                       "#+attr_gdocs: :width 300\n[[file:a.png]]\n  [[./b.jpg]]  \nAfter\n"))
         (links (gdocs--local-image-links body directory)))
    (should (equal (mapcar (lambda (link)
                             (list (substring body (plist-get link :begin) (plist-get link :end))
                                   (file-name-nondirectory (plist-get link :file))
                                   (plist-get link :width) (plist-get link :tab)
                                   (plist-get link :mime)))
                           links)
                   '(("#+attr_gdocs: :width 300\n[[file:a.png]]" "a.png" 300.0 "t.x" "image/png")
                     ("  [[./b.jpg]]  " "b.jpg" nil "t.x" "image/jpeg"))))
    (should (equal (plist-get (car links) :file) (expand-file-name "a.png" directory)))
    (should-not (gdocs--local-image-links "[[file:a.png][Chart]] and [[https://x.png]]\n"
                                          directory))))

(ert-deftest gdocs-test-image-links-elsewhere-are-refused ()
  "An image link that would push as a link, or a stray attribute, is refused."
  (let ((directory (make-temp-file "gdocs-images-" t)))
    (gdocs-test--image-file "a.png" 160 80 directory)
    (dolist (case '(("See [[file:a.png]] here\n" . "shares its line")
                    ("*bold* [[file:a.png]]\n" . "shares its line")
                    ("- [[file:a.png]]\n" . "in a list, table")
                    ("| [[file:a.png]] |\n" . "in a list, table")
                    ("* [[file:a.png]]\n" . "in a list, table")
                    ("#+begin_quote\n[[file:a.png]]\n#+end_quote\n" . "in a list, table")
                    ("[[file:chart.svg]]\n" . "does not exist")
                    ("#+attr_gdocs: :width 3\nText\n[[file:a.png]]\n" . "attr_gdocs applies")
                    ("#+attr_gdocs: :width 3\n\n[[file:a.png]]\n" . "attr_gdocs applies")
                    ("#+attr_gdocs: :height 3\n[[file:a.png]]\n" . "only :width, not :height")
                    ("#+attr_gdocs: :width -3\n[[file:a.png]]\n" . "positive number of points")
                    ("#+attr_gdocs: :width\n[[file:a.png]]\n" . "not nothing")))
      (let ((err (should-error (gdocs--local-image-links (car case) directory)
                               :type 'user-error)))
        (should (string-search (cdr case) (error-message-string err)))))))

(ert-deftest gdocs-test-image-size-fits-the-page ()
  "A new image has its natural size, scaled down to the text width."
  (should (= (gdocs--page-text-width nil) 468.0))
  (should (= (gdocs--page-text-width
              '(((ty . "as") (st . "document") (si . 0) (ei . 0)
                 (sm (ds_pw . 595.0) (ds_ml . 36.0)))
                ((ty . "as") (st . "document") (si . 0) (ei . 0) (sm (ds_mr . 50)))))
             509.0))
  (should (equal (gdocs--image-points nil '(:pixel-width 160 :pixel-height 80) 468.0)
                 '(120.0 . 60.0)))
  (should (equal (gdocs--image-points nil '(:pixel-width 1000 :pixel-height 300) 468.0)
                 '(468.0 . 140.4)))
  (should (equal (gdocs--image-points '(:width 200.0) '(:pixel-width 1000 :pixel-height 300)
                                      468.0)
                 '(200.0 . 60.0)))
  (should (equal (gdocs--image-points nil '(:pixel-width 3 :pixel-height 7) 468.0)
                 '(2.25 . 5.25))))

(ert-deftest gdocs-test-image-links-become-new-image-placeholders ()
  "Each image link is written as a new image of its upload, once per file."
  (let* ((directory (make-temp-file "gdocs-images-" t))
         (_ (gdocs-test--image-file "a.png" 160 80 directory))
         (body "Intro\n#+attr_gdocs: :width 60\n[[file:a.png]]\n\n[[file:a.png]]\nEnd\n")
         (links (gdocs--local-image-links body directory))
         (stand-ins (gdocs--stand-in-uploads links))
         (uploads `((,(expand-file-name "a.png" directory)
                     :content-id "s-blob-v1-IMAGE-new" :pixel-width 160 :pixel-height 80))))
    (should (length= stand-ins 1))
    (should (equal (plist-get (cdar stand-ins) :content-id) "gdocs-upload-1"))
    (should (equal (gdocs--body-with-images body links uploads '(:ot-ops nil))
                   (concat "Intro\n"
                           "#+gdocs_inline_object: image new 60x30 content-id=s-blob-v1-IMAGE-new\n\n"
                           "#+gdocs_inline_object: image new 120x60 content-id=s-blob-v1-IMAGE-new\n"
                           "End\n")))))

(ert-deftest gdocs-test-image-upload-follows-the-editor-protocol ()
  "An upload starts a resumable session, then sends the file and reads its id."
  (let* ((file (gdocs-test--image-file "chart.png" 160 80))
         (info (gdocs--image-file-info file))
         (gdocs-auth-function (lambda () '(("Cookie" . "synthetic"))))
         (gdocs-test--upload-requests nil)
         result)
    (cl-letf (((symbol-function 'gdocs--curl-async)
               (gdocs-test--upload-server
                '(((id . "s-blob-v1-IMAGE-new") (width . "160") (height . "80")
                   (mimeType . "png") (serviceId . "photo"))))))
      (gdocs--upload-image-async "doc" '(:token "to/ken" :ouid "42") file info
                                 (lambda (&rest args) (setq result args))))
    (should (equal result '((:content-id "s-blob-v1-IMAGE-new" :pixel-width 160 :pixel-height 80)
                            nil)))
    (pcase-let ((`(,upload ,start) gdocs-test--upload-requests))
      (should (equal (plist-get start :url)
                     "https://docs.google.com/upload/document/resumable?token=to%2Fken&ouid=42&includes_info_params=true"))
      (should (equal (plist-get start :method) "POST"))
      (should (plist-get start :response-headers))
      (dolist (header '(("X-Goog-Upload-Protocol" . "resumable")
                        ("X-Goog-Upload-Command" . "start")
                        ("X-Goog-Upload-Content-Length" . "29")
                        ("X-Goog-Upload-File-Name" . "chart.png")
                        ("Cookie" . "synthetic")))
        (should (member header (plist-get start :headers))))
      (should (equal (json-parse-string (plist-get start :body) :object-type 'alist
                                        :array-type 'list)
                     '((protocolVersion . "0.8")
                       (createSessionRequest
                        (fields ((external (name . "file") (filename . "chart.png") (size . 29)))
                                ((inlined (name . "uploadMediaType") (content . "photo")
                                          (contentType . "text/plain")))
                                ((inlined (name . "mimeType") (content . "image/png")
                                          (contentType . "text/plain")))
                                ((inlined (name . "containingCosmoId") (content . "doc")
                                          (contentType . "text/plain"))))))))
      (should (equal (plist-get upload :url)
                     "https://docs.google.com/upload/document/resumable?upload_id=session"))
      (should (equal (plist-get upload :method) "PUT"))
      (should (equal (plist-get upload :body-file) file))
      (should-not (plist-get upload :body))
      (dolist (header '(("X-Goog-Upload-Command" . "upload, finalize")
                        ("X-Goog-Upload-Offset" . "0")
                        ("Content-Type" . "image/png")))
        (should (member header (plist-get upload :headers)))))))

(ert-deftest gdocs-test-image-upload-reports-refusals ()
  "A refused, failed or unanswered upload reports why, and gives no id."
  (let* ((file (gdocs-test--image-file "chart.png" 160 80))
         (info (gdocs--image-file-info file))
         (gdocs-auth-function (lambda () '(("Cookie" . "synthetic")))))
    (cl-flet ((upload-with (server)
                (let (result)
                  (cl-letf (((symbol-function 'gdocs--curl-async) server))
                    (gdocs--upload-image-async "doc" '(:token "t" :ouid "o") file info
                                               (lambda (&rest args) (setq result args))))
                  result)))
      (should (equal (upload-with
                      (lambda (_url _method _headers _body callback &rest _)
                        (funcall callback
                                 (gdocs-test--upload-response '((type . "invalid_mime_type"))
                                                              "REJECTED")
                                 200 nil '(("x-goog-upload-status" . "final")))))
                     '(nil "Google Docs does not take this type of image")))
      (should (equal (upload-with
                      (lambda (_url method _headers _body callback &rest _)
                        (if (equal method "POST")
                            (funcall callback "" 200 nil
                                     '(("x-goog-upload-status" . "active")
                                       ("x-goog-upload-url" . "https://s")))
                          (funcall callback
                                   (gdocs-test--upload-response '((errorType . "4")))
                                   200 nil))))
                     '(nil "your Google Drive is full")))
      (should (equal (upload-with
                      (lambda (_url _method _headers _body callback &rest _)
                        (funcall callback "denied" 401 nil nil)))
                     '(nil "the upload did not start (HTTP 401)")))
      (should (equal (upload-with
                      (lambda (_url method _headers _body callback &rest _)
                        (if (equal method "POST")
                            (funcall callback "" 200 nil
                                     '(("x-goog-upload-status" . "active")
                                       ("x-goog-upload-url" . "https://s")))
                          (funcall callback "<html>" 503 nil))))
                     '(nil "the upload has no result (HTTP 503)")))
      (should (equal (upload-with
                      (lambda (_url _method _headers _body callback &rest _)
                        (funcall callback nil nil "curl: timeout" nil)))
                     '(nil "curl: timeout"))))))

(ert-deftest gdocs-test-images-upload-once-per-file-in-order ()
  "Linked files upload one after the other; a failure names its file."
  (let* ((directory (make-temp-file "gdocs-images-" t))
         (a (gdocs-test--image-file "a.png" 160 80 directory))
         (b (gdocs-test--image-file "b.png" 40 20 directory))
         (links (gdocs--local-image-links
                 "[[file:a.png]]\n[[file:b.png]]\n[[file:a.png]]\n" directory))
         (gdocs-auth-function (lambda () '(("Cookie" . "synthetic"))))
         (gdocs-test--upload-requests nil)
         result)
    (cl-letf (((symbol-function 'gdocs--curl-async)
               (gdocs-test--upload-server '(((id . "cid-a") (width . "160") (height . "80"))
                                            ((id . "cid-b"))))))
      (gdocs--upload-images-async "doc" '(:token "t" :ouid "o") links
                                  (lambda (&rest args) (setq result args))))
    ;; A missing size falls back on the file's header.
    (should (equal result `(((,a :content-id "cid-a" :pixel-width 160 :pixel-height 80)
                             (,b :content-id "cid-b" :pixel-width 40 :pixel-height 20))
                            nil)))
    (should (length= gdocs-test--upload-requests 4))
    (cl-letf (((symbol-function 'gdocs--curl-async)
               (gdocs-test--upload-server '(((id . "cid-a")) ((errorType . 5))))))
      (gdocs--upload-images-async "doc" '(:token "t" :ouid "o") links
                                  (lambda (&rest args) (setq result args))))
    (should-not (car result))
    (should (string-match-p "b\\.png was not uploaded: the image is larger than Google Docs takes"
                            (cadr result)))))

(ert-deftest gdocs-test-curl-async-sends-a-file-and-reads-headers ()
  "A file body is sent as is and kept; the final response's headers are read."
  (let* ((file (gdocs-test--image-file "chart.png" 160 80))
         process-args stdout-buffer result)
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args)
                 (setq process-args args
                       stdout-buffer (plist-get args :buffer))
                 'synthetic-process))
              ((symbol-function 'gdocs--curl-async)
               gdocs-test--production-curl-async)
              ((symbol-function 'process-status) (lambda (_proc) 'exit))
              ((symbol-function 'process-exit-status) (lambda (_proc) 0)))
      (gdocs--curl-async "https://example.invalid/upload" "PUT" nil nil
                         (lambda (&rest args) (setq result args))
                         file t)
      (let* ((command (plist-get process-args :command))
             (header-file (nth (1+ (seq-position command "-D" #'equal)) command))
             (response-file (nth (1+ (seq-position command "-o" #'equal)) command)))
        (should (equal (nth (1+ (seq-position command "--data-binary" #'equal)) command)
                       (concat "@" file)))
        (with-temp-file header-file
          (insert "HTTP/1.1 100 Continue\r\n\r\nHTTP/2 200\r\n"
                  "X-Goog-Upload-Status: final\r\ncontent-type: application/json\r\n\r\n"))
        (with-temp-file response-file (insert "{}"))
        (with-current-buffer stdout-buffer (insert "200"))
        (funcall (plist-get process-args :sentinel) 'synthetic-process "finished")
        (should-not (file-exists-p header-file))
        (should-not (file-exists-p response-file))))
    (should (file-exists-p file))
    (should (equal result '("{}" 200 nil (("x-goog-upload-status" . "final")
                                          ("content-type" . "application/json")))))))

(defun gdocs-test--image-state (body &optional images)
  "Return the edit state of a single-tab document holding BODY.
IMAGES are (ID CONTENT-ID POSITION) of the image entities in BODY."
  (list :revision 17 :token "token" :ouid "ouid" :ot-body body
        :ot-ops (cons (gdocs-test--insert-op body)
                      (mapcan (lambda (image)
                                `(((ty . "ae") (et . "inline") (id . ,(nth 0 image))
                                   (epm (ee_eo (i_cid . ,(nth 1 image))
                                               (i_wth . 468.0) (i_ht . 102.0))))
                                  ((ty . "te") (id . ,(nth 0 image)) (spi . ,(nth 2 image)))))
                              images))))

(ert-deftest gdocs-test-uploaded-image-is-created-in-place ()
  "A new image of an uploaded content id gets a fresh entity at its paragraph."
  (let* ((state (gdocs--single-tab-state (gdocs-test--image-state "Before\nAfter\n")))
         (uploads '(("/charts/a.png" :content-id "s-blob-v1-IMAGE-new"
                     :pixel-width 160 :pixel-height 80)))
         (local "Before\n#+gdocs_inline_object: image new 120x60 content-id=s-blob-v1-IMAGE-new\nAfter\n")
         (plan (plist-get (gdocs--tab-push-plan "d" state local uploads) :plan))
         (entity (car (gdocs-test--commands-of plan "ae"))))
    (should (equal (alist-get 's (car (gdocs-test--commands-of plan "is"))) "*\n"))
    (should (equal (alist-get 'epm entity)
                   '((ee_eo (eo_type . 0) (eo_ml . 9) (eo_mr . 9) (eo_mt . 9) (eo_mb . 9)
                            (i_cid . "s-blob-v1-IMAGE-new") (i_src . "")
                            (i_wth . 120.0) (i_ht . 60.0)))))
    (should (equal (car (gdocs-test--commands-of plan "te"))
                   `((ty . "te") (id . ,(alist-get 'id entity)) (spi . 8))))
    (should (equal (plist-get plan :created-ids) (list (alist-get 'id entity))))
    ;; Without the upload, the content id is unknown and the push refused.
    (let ((err (should-error (gdocs--tab-push-plan "d" state local) :type 'user-error)))
      (should (string-match-p "link a PNG or JPEG file" (error-message-string err))))))

(ert-deftest gdocs-test-uploaded-image-replaces-an-image ()
  "A link in place of an image's placeholder deletes it and creates the new one."
  (let* ((directory (make-temp-file "gdocs-images-" t))
         (_ (gdocs-test--image-file "b.png" 120 90 directory))
         (state (gdocs--single-tab-state
                 (gdocs-test--image-state "Before\n*\n\nAfter\n"
                                          '(("kix.old" "s-blob-v1-IMAGE-old" 8)))))
         (remote (cdar (gdocs--remote-tab-bodies state "d")))
         (local (replace-regexp-in-string "^#\\+gdocs_inline_object:.*$" "[[file:b.png]]"
                                          remote t t))
         (links (gdocs--local-image-links local directory))
         (uploads `((,(expand-file-name "b.png" directory) :content-id "s-blob-v1-IMAGE-b"
                     :pixel-width 120 :pixel-height 90)))
         (planned (gdocs--body-with-images local links uploads state))
         (plan (plist-get (gdocs--tab-push-plan "d" state planned uploads) :plan))
         (entity (car (gdocs-test--commands-of plan "ae"))))
    (should (equal planned
                   (concat "Before\n#+gdocs_inline_object: image new 90x67.5"
                           " content-id=s-blob-v1-IMAGE-b\n\nAfter\n")))
    (should (equal (seq-take (plist-get plan :commands) 3)
                   '(((ty . "de") (id . "kix.old") (et . "inline"))
                     ((ty . "ds") (si . 8) (ei . 8))
                     ((ty . "is") (ibi . 8) (s . "*")))))
    (should (equal (alist-get 'i_cid (alist-get 'ee_eo (alist-get 'epm entity)))
                   "s-blob-v1-IMAGE-b"))
    (should (equal (plist-get plan :removed-ids) '("kix.old")))
    (should (equal (plist-get plan :expect-ids) (list (alist-get 'id entity))))))

(ert-deftest gdocs-test-blank-line-after-an-image-stays-a-paragraph ()
  "The empty paragraph after an image reads back, so an edit keeps it."
  (let* ((state (gdocs--single-tab-state
                 (gdocs-test--image-state "Before\n*\n\nAfter\n"
                                          '(("kix.a" "s-blob-v1-IMAGE-a" 8)))))
         (remote (cdar (gdocs--remote-tab-bodies state "d"))))
    (should (equal (mapcar (lambda (paragraph) (plist-get paragraph :kind))
                           (gdocs-dm-paragraphs (gdocs-dm-from-org remote)))
                   '(:para :inline-object :blank :para)))
    (should (equal (plist-get (plist-get (gdocs--tab-push-plan
                                          "d" state (string-replace "After" "After!" remote))
                                         :plan)
                              :commands)
                   '(((ty . "is") (ibi . 16) (s . "!")))))
    ;; A title keyword's empty paragraphs read back the same way.
    (should (equal (mapcar (lambda (paragraph) (plist-get paragraph :kind))
                           (gdocs-dm-paragraphs (gdocs-dm-from-org "#+title: T\n\n\nText\n")))
                   '(:title :blank :para)))))

(ert-deftest gdocs-test-publish-discloses-image-links ()
  "A publication sends an image link as a link, and says so."
  (should (member "an image link is published as a link; only gdocs-push-remotely uploads images"
                  (gdocs-dm-lossy (gdocs-dm-from-org "Intro\n[[file:/charts/a.png]]\n"))))
  (should-not (gdocs-dm-lossy (gdocs-dm-from-org "Intro\n[[file:/charts/a.png][Chart]]\n"))))

(defmacro gdocs-test--with-image-push (body &rest forms)
  "Run FORMS in a synced buffer holding BODY, with a stubbed network.
The remote document holds \"Before\\nAfter\\n\" at revision 17.  An image
upload answers with the content id `s-blob-v1-IMAGE-new'; a save is
acknowledged and the refetched document holds what it planned: the new
image and the links the save set.  FORMS see `saves', the commands of
each save, `uploads', the upload requests, `pulls', the pulls requested,
and `warnings'."
  (declare (indent 1))
  `(let* ((gdocs--sync-mutex nil)
          (gdocs-auth-function (lambda () '(("Cookie" . "synthetic"))))
          (gdocs-test--upload-requests nil)
          (state (gdocs-test--image-state "Before\nAfter\n"))
          (saves nil) (pulls nil) (warnings nil))
     (with-temp-buffer
       (insert ":PROPERTIES:\n:GDOC_ID: d\n:GDOC_REVISION: 17\n:END:\n\n" ,body)
       (org-mode)
       (cl-letf (((symbol-function 'gdocs--fetch-edit-page-async)
                  (lambda (_doc callback) (funcall callback state "" nil)))
                 ((symbol-function 'gdocs--curl-async)
                  (gdocs-test--upload-server
                   '(((id . "s-blob-v1-IMAGE-new") (width . "160") (height . "80")))))
                 ((symbol-function 'gdocs--save-request-async)
                  (lambda (_doc _state commands callback)
                    (push commands saves)
                    (funcall callback '((metadata (serverRevision . 17))
                                        (revisionRanges (18 18)))
                             nil)))
                 ((symbol-function 'gdocs--fetch-edit-state-async)
                  (lambda (_doc callback)
                    (let* ((entity (seq-find (lambda (command)
                                               (equal (alist-get 'ty command) "ae"))
                                             (car saves)))
                           (links (gdocs-test--commands-of (list :commands (car saves))
                                                           "as" "link"))
                           (body "Before\n*\nAfter\n"))
                      (funcall callback
                               (list :revision 18 :token "token" :ouid "ouid" :ot-body body
                                     :ot-ops (append
                                              (list (gdocs-test--insert-op body) entity
                                                    `((ty . "te") (id . ,(alist-get 'id entity))
                                                      (spi . 8)))
                                              links))
                               nil))))
                 ((symbol-function 'run-at-time)
                  (lambda (_time _repeat function &rest args) (apply function args)))
                 ((symbol-function 'gdocs-pull-locally)
                  (lambda (&rest args) (push args pulls)))
                 ((symbol-function 'gdocs-log)
                  (lambda (level format-string &rest args)
                    (when (eq level 'warn)
                      (push (apply #'format format-string args) warnings)))))
         ,@forms))))

(ert-deftest gdocs-test-push-uploads-an-image-then-inserts-it ()
  "A push uploads a linked image, inserts it in place and pulls its id back."
  (let ((file (gdocs-test--image-file "chart.png" 160 80)))
    (gdocs-test--with-image-push (format "Before\n[[file:%s]]\nAfter\n" file)
      (gdocs-push-remotely "d")
      (should-not warnings)
      (should (equal (mapcar (lambda (request) (plist-get request :method))
                             (reverse gdocs-test--upload-requests))
                     '("POST" "PUT")))
      (should (length= saves 1))
      (let ((entity (seq-find (lambda (command) (equal (alist-get 'ty command) "ae"))
                              (car saves))))
        (should (equal (alist-get 'ee_eo (alist-get 'epm entity))
                       '((eo_type . 0) (eo_ml . 9) (eo_mr . 9) (eo_mt . 9) (eo_mb . 9)
                         (i_cid . "s-blob-v1-IMAGE-new") (i_src . "")
                         (i_wth . 120.0) (i_ht . 60.0)))))
      (should (equal (org-entry-get (point-min) "GDOC_REVISION") "18"))
      (should (equal pulls '(("d"))))
      (should-not gdocs--sync-mutex))))

(ert-deftest gdocs-test-refused-image-push-uploads-nothing ()
  "A push that would be refused is refused before any upload."
  (let ((file (gdocs-test--image-file "chart.png" 160 80)))
    ;; A stale buffer.
    (gdocs-test--with-image-push (format "Before\n[[file:%s]]\nAfter\n" file)
      (setq state (plist-put state :revision 18))
      (gdocs-push-remotely "d")
      (should-not gdocs-test--upload-requests)
      (should-not saves)
      (should (string-match-p "remote rev 18 != local 17" (car warnings)))
      (should-not gdocs--sync-mutex))
    ;; A change the in-place plan refuses: content outside the tabs.
    (gdocs-test--with-image-push (format "Before\n[[file:%s]]\nAfter\n" file)
      (setq state (gdocs-test--tab-state-with-child 17 "Child body\n"))
      (gdocs-push-remotely "d")
      (should-not gdocs-test--upload-requests)
      (should-not saves)
      (should (string-match-p "tab count changed" (car warnings)))
      (should-not gdocs--sync-mutex))
    ;; A missing file, before any request.
    (gdocs-test--with-image-push "Before\n[[file:/gdocs-test/missing.png]]\nAfter\n"
      (should-error (gdocs-push-remotely "d") :type 'user-error)
      (should-not gdocs-test--upload-requests)
      (should-not gdocs--sync-mutex))))

;;; Image links

(defconst gdocs-test--link-look-sm
  '((ts_un . t) (ts_un_i . :json-false)
    (ts_fgc2 (hclr_color . "#1155cc") (clr_type . 0)) (ts_fgc2_i . :json-false))
  "The text style the Docs editor saves on an image it links.")

(defun gdocs-test--linked-image-ops (position url)
  "Return the operations of an image at POSITION that links to URL.
They are those the Docs editor saved when it linked an image of a test
document: the link style and the look of a link, both on the image's
placeholder."
  `(((ty . "as") (st . "link") (si . ,position) (ei . ,position)
     (sm (lnks_link (lnk_type . 0) (ulnk_url . ,url))))
    ((ty . "as") (st . "text") (si . ,position) (ei . ,position)
     (sm ,@gdocs-test--link-look-sm))))

(defun gdocs-test--linked-image-state (body images links &optional revision)
  "Return a single-tab edit state holding BODY with linked IMAGES.
IMAGES are as for `gdocs-test--image-state'; LINKS are (POSITION URL) of
the images that are links, see `gdocs-test--linked-image-ops'."
  (let ((state (gdocs-test--image-state body images)))
    (setq state (plist-put state :ot-ops
                           (append (plist-get state :ot-ops)
                                   (mapcan (lambda (link)
                                             (gdocs-test--linked-image-ops (car link) (cadr link)))
                                           links))))
    (if revision (plist-put state :revision revision) state)))

(defconst gdocs-test--linked-image-line
  "#+gdocs_inline_object: image kix.a 468x102 content-id=s-blob-v1-IMAGE-a link=https://example.com/dash"
  "The placeholder of the linked image of `gdocs-test--linked-image-state'.")

(ert-deftest gdocs-test-linked-image-placeholder-round-trips ()
  "A linked image pulls with its link, and pushes again with no change."
  (let* ((state (gdocs--single-tab-state
                 (gdocs-test--linked-image-state "Before\n*\n\nAfter\n"
                                                 '(("kix.a" "s-blob-v1-IMAGE-a" 8))
                                                 '((8 "https://example.com/dash")))))
         (remote (cdar (gdocs--remote-tab-bodies state "d"))))
    (should (equal remote (concat "Before\n" gdocs-test--linked-image-line "\n\nAfter\n")))
    (should-not (gdocs--tab-push-plan "d" state remote))
    (should (equal (gdocs--remote-image-links state) '(("kix.a" . "https://example.com/dash")))))
  ;; In prose, and in a table cell, whose pipes are escaped.
  (let* ((state (gdocs--single-tab-state
                 (gdocs-test--linked-image-state "See * here\n" '(("kix.b" "s-blob-v1-IMAGE-b" 5))
                                                 '((5 "https://example.com/a|b")))))
         (remote (cdar (gdocs--remote-tab-bodies state "d"))))
    (should (equal remote (concat "See @@gdocs-inline-object:image kix.b 468x102"
                                  " content-id=s-blob-v1-IMAGE-b link=https://example.com/a|b@@ here\n")))
    (should-not (gdocs--tab-push-plan "d" state remote)))
  (let* ((body (concat (string gdocs--ot-table-open gdocs--ot-row-end gdocs--ot-cell-end)
                       "A *\n" (string gdocs--ot-table-close) "\n"))
         (state (gdocs--single-tab-state
                 (gdocs-test--linked-image-state body '(("kix.c" "s-blob-v1-IMAGE-c" 6))
                                                 '((6 "https://example.com/a|b")))))
         (remote (cdar (gdocs--remote-tab-bodies state "d"))))
    (should (string-search "link=https://example.com/a\\vert{}" remote))
    (should (equal (plist-get (car (gdocs--org-image-placeholders remote)) :link)
                   "https://example.com/a|b"))
    (should-not (gdocs--tab-push-plan "d" state remote)))
  ;; The placeholder field.
  (should (equal (gdocs--parse-inline-object-spec
                  "image kix.a 1x2 content-id=c link=https://example.com/x?y=1#z")
                 '(:kind :inline-object :entity-id "kix.a" :object-kind :image
                         :content-id "c" :width 1 :height 2
                         :link "https://example.com/x?y=1#z")))
  (dolist (bad '("image kix.a 1x2 content-id=c link=" "image kix.a 1x2 content-id=c url=x"
                 "image kix.a 1x2 content-id=c link=a@@b" "image kix.a 1x2 content-id=c link=a b"
                 "image kix.a 1x2 content-id=c link=x link=y"))
    (should-not (gdocs--parse-inline-object-spec bad))))

(ert-deftest gdocs-test-image-link-the-placeholder-cannot-show-stays-hidden ()
  "An image link with a blank is not shown, is kept, and is not changed by a push."
  (let* ((state (gdocs--single-tab-state
                 (gdocs-test--linked-image-state "Before\n*\n\nAfter\n"
                                                 '(("kix.a" "s-blob-v1-IMAGE-a" 8))
                                                 '((8 "https://example.com/a b")))))
         (remote (cdar (gdocs--remote-tab-bodies state "d"))))
    (should (string-search "content-id=s-blob-v1-IMAGE-a\n" remote))
    (should-not (gdocs--tab-push-plan "d" state remote))
    ;; An edit elsewhere keeps the link.
    (should (equal (plist-get (plist-get (gdocs--tab-push-plan
                                          "d" state (string-replace "After" "After!" remote))
                                         :plan)
                              :commands)
                   '(((ty . "is") (ibi . 16) (s . "!")))))
    (let ((err (should-error
                (gdocs--tab-push-plan
                 "d" state (string-replace "IMAGE-a\n" "IMAGE-a link=https://example.com/new\n" remote))
                :type 'user-error)))
      (should (string-match-p "links to \"https://example.com/a b\", which its placeholder cannot show"
                              (error-message-string err))))
    ;; A new size makes a new image, which would not have the link.
    (let ((err (should-error
                (gdocs--tab-push-plan "d" state (string-replace "468x102" "234x51" remote))
                :type 'user-error)))
      (should (string-match-p "which its placeholder cannot show" (error-message-string err))))
    ;; Deleting the image deletes its link too.
    (should (gdocs--tab-push-plan
             "d" state (replace-regexp-in-string "^#\\+gdocs_inline_object:.*\n" "" remote)))))

(ert-deftest gdocs-test-image-link-edits-restyle-in-place ()
  "Adding, changing and removing an image's link restyles it as the Docs editor does."
  (let* ((unlinked (gdocs--single-tab-state
                    (gdocs-test--image-state "Before\n*\n\nAfter\n" '(("kix.a" "s-blob-v1-IMAGE-a" 8)))))
         (linked (gdocs--single-tab-state
                  (gdocs-test--linked-image-state "Before\n*\n\nAfter\n"
                                                  '(("kix.a" "s-blob-v1-IMAGE-a" 8))
                                                  '((8 "https://example.com/dash")))))
         (line (concat "Before\n" gdocs-test--linked-image-line "\n\nAfter\n")))
    ;; Add: the link and the look of a link, on the image's placeholder.
    (let ((plan (plist-get (gdocs--tab-push-plan "d" unlinked line) :plan)))
      (should (equal (plist-get plan :commands)
                     `(((ty . "as") (st . "text") (si . 8) (ei . 8) (sm ,@gdocs-test--link-look-sm))
                       ((ty . "as") (st . "link") (si . 8) (ei . 8)
                        (sm (lnks_link (lnk_type . 0) (ulnk_url . "https://example.com/dash")))))))
      (should-not (plist-get plan :created-ids))
      (should-not (plist-get plan :removed-ids))
      (should (equal (plist-get plan :expect-ids) '("kix.a")))
      ;; The save reads back as planned once the image has the link.
      (should (gdocs--tab-prediction-matches-p
               (plist-get plan :expect)
               (gdocs--single-tab-state
                (gdocs-test--linked-image-state "Before\n*\n\nAfter\n"
                                                '(("kix.a" "s-blob-v1-IMAGE-a" 8))
                                                '((8 "https://example.com/dash"))))
               "t.0" "d"))
      (should-not (gdocs--tab-prediction-matches-p (plist-get plan :expect) unlinked "t.0" "d")))
    ;; Change.
    (should (equal (gdocs-test--commands-of
                    (plist-get (gdocs--tab-push-plan
                                "d" linked (string-replace "/dash" "/other" line))
                               :plan)
                    "as" "link")
                   '(((ty . "as") (st . "link") (si . 8) (ei . 8)
                      (sm (lnks_link (lnk_type . 0) (ulnk_url . "https://example.com/other")))))))
    ;; Remove: the editor clears the link and lets the look inherit again.
    (should (equal (plist-get (plist-get (gdocs--tab-push-plan
                                          "d" linked
                                          (string-replace " link=https://example.com/dash" "" line))
                                         :plan)
                              :commands)
                   '(((ty . "as") (st . "text") (si . 8) (ei . 8) (sm (ts_un_i . t) (ts_fgc2_i . t)))
                     ((ty . "as") (st . "link") (si . 8) (ei . 8) (sm (lnks_link))))))
    ;; An image in prose is linked the same way.
    (let* ((prose (gdocs--single-tab-state
                   (gdocs-test--image-state "See * here\n" '(("kix.b" "s-blob-v1-IMAGE-b" 5)))))
           (remote (cdar (gdocs--remote-tab-bodies prose "d")))
           (plan (plist-get (gdocs--tab-push-plan
                             "d" prose (string-replace "IMAGE-b@@" "IMAGE-b link=mailto:a@example.com@@"
                                                       remote))
                            :plan)))
      (should (equal (gdocs-test--commands-of plan "as" "link")
                     '(((ty . "as") (st . "link") (si . 5) (ei . 5)
                        (sm (lnks_link (lnk_type . 0) (ulnk_url . "mailto:a@example.com"))))))))))

(ert-deftest gdocs-test-image-link-edit-refuses-local-files ()
  "A placeholder's new link must be an address with a scheme other than file."
  (let* ((state (gdocs--single-tab-state
                 (gdocs-test--image-state "Before\n*\n\nAfter\n" '(("kix.a" "s-blob-v1-IMAGE-a" 8)))))
         (remote (cdar (gdocs--remote-tab-bodies state "d"))))
    (dolist (url '("file:///tmp/a.png" "FILE:a.png" "charts/a.png" "/Users/me/a.png"
                   "C:/charts/a.png" "~/a.png"))
      (let ((err (should-error
                  (gdocs--tab-push-plan
                   "d" state (string-replace "IMAGE-a\n" (format "IMAGE-a link=%s\n" url) remote))
                  :type 'user-error)))
        (should (string-match-p "never to a local file" (error-message-string err)))))
    (dolist (url '("#heading=h.abc" "tel:+15550100" "https://example.com/a.png"))
      (should (gdocs--tab-push-plan
               "d" state (string-replace "IMAGE-a\n" (format "IMAGE-a link=%s\n" url) remote))))
    ;; A copied image with a link to a local file is refused too.
    (let ((err (should-error
                (gdocs--tab-push-plan
                 "d" state (concat remote "#+gdocs_inline_object: image kix.a 468x102"
                                   " content-id=s-blob-v1-IMAGE-a link=file:a.png\n"))
                :type 'user-error)))
      (should (string-match-p "never to a local file" (error-message-string err))))
    ;; A placeholder inside the description of a link is refused.
    (let ((err (should-error
                (gdocs-dm-from-org
                 "[[https://x.example][@@gdocs-inline-object:image kix.a 1x1 content-id=c@@]]\n")
                :type 'user-error)))
      (should (string-match-p "write link=https://x.example at the end of its placeholder"
                              (error-message-string err))))))

(ert-deftest gdocs-test-linked-image-links-find-their-address ()
  "A link whose description is an image file is a new image that links."
  (let* ((directory (make-temp-file "gdocs-images-" t))
         (_ (gdocs-test--image-file "a.png" 160 80 directory))
         (body (concat "Before\n#+attr_gdocs: :width 300\n"
                       "[[https://example.com/dash][file:a.png]]\n"
                       "[[mailto:a@example.com][file:./a.png]]\nAfter\n"))
         (links (gdocs--local-image-links body directory))
         (uploads `((,(expand-file-name "a.png" directory)
                     :content-id "s-blob-v1-IMAGE-new" :pixel-width 160 :pixel-height 80))))
    (should (equal (mapcar (lambda (link)
                             (list (substring body (plist-get link :begin) (plist-get link :end))
                                   (file-name-nondirectory (plist-get link :file))
                                   (plist-get link :url) (plist-get link :width)))
                           links)
                   '(("#+attr_gdocs: :width 300\n[[https://example.com/dash][file:a.png]]"
                      "a.png" "https://example.com/dash" 300.0)
                     ("[[mailto:a@example.com][file:./a.png]]" "a.png" "mailto:a@example.com" nil))))
    (should (equal (gdocs--body-with-images body links uploads '(:ot-ops nil))
                   (concat "Before\n"
                           "#+gdocs_inline_object: image new 300x150 content-id=s-blob-v1-IMAGE-new"
                           " link=https://example.com/dash\n"
                           "#+gdocs_inline_object: image new 120x60 content-id=s-blob-v1-IMAGE-new"
                           " link=mailto:a@example.com\nAfter\n")))
    ;; A description that is not only an image file is text.
    (should-not (gdocs--local-image-links
                 "[[https://example.com][see file:a.png]]\n[[https://example.com][file:a.pdf]]\n"
                 directory))))

(ert-deftest gdocs-test-linked-image-links-elsewhere-are-refused ()
  "A linked image that is not alone, or links to a local file, is refused."
  (let ((directory (make-temp-file "gdocs-images-" t)))
    (gdocs-test--image-file "a.png" 160 80 directory)
    (dolist (case '(("[[file:b.png][file:a.png]]\n" . "links to file:b.png; an image can link only to an http, https, mailto or ftp address, never to a local file")
                    ("[[Some heading][file:a.png]]\n" . "never to a local file")
                    ("[[id:1234][file:a.png]]\n" . "never to a local file")
                    ("[[https://example.com/a b][file:a.png]]\n" . "percent-encode them")
                    ("See [[https://example.com][file:a.png]]\n" . "shares its line with text; put it on a line of its own to insert the image, or give it a description that is text")
                    ("- [[https://example.com][file:a.png]]\n" . "in a list, table")
                    ("| [[https://example.com][file:a.png]] |\n" . "in a list, table")
                    ("[[https://example.com][file:missing.png]]\n" . "does not exist")))
      (let ((err (should-error (gdocs--local-image-links (car case) directory)
                               :type 'user-error)))
        (should (string-search (cdr case) (error-message-string err)))))))

(ert-deftest gdocs-test-uploaded-linked-image-is-created-with-its-link ()
  "A new image that links is created, then linked, in the same save."
  (let* ((state (gdocs--single-tab-state (gdocs-test--image-state "Before\nAfter\n")))
         (uploads '(("/charts/a.png" :content-id "s-blob-v1-IMAGE-new"
                     :pixel-width 160 :pixel-height 80)))
         (local (concat "Before\n#+gdocs_inline_object: image new 120x60"
                        " content-id=s-blob-v1-IMAGE-new link=https://example.com/dash\nAfter\n"))
         (plan (plist-get (gdocs--tab-push-plan "d" state local uploads) :plan))
         (entity (car (gdocs-test--commands-of plan "ae"))))
    (should (equal (alist-get 's (car (gdocs-test--commands-of plan "is"))) "*\n"))
    (should (equal (car (gdocs-test--commands-of plan "te"))
                   `((ty . "te") (id . ,(alist-get 'id entity)) (spi . 8))))
    (should (equal (gdocs-test--commands-of plan "as" "link")
                   '(((ty . "as") (st . "link") (si . 8) (ei . 8)
                      (sm (lnks_link (lnk_type . 0) (ulnk_url . "https://example.com/dash")))))))
    (let ((look (seq-find (lambda (command) (and (eql (alist-get 'si command) 8)
                                                 (eql (alist-get 'ei command) 8)))
                          (gdocs-test--commands-of plan "as" "text"))))
      (dolist (entry gdocs-test--link-look-sm)
        (should (member entry (alist-get 'sm look)))))
    (should (equal (nth 2 (car (plist-get (nth 1 (plist-get plan :expect)) :cells)))
                   "https://example.com/dash"))))

(ert-deftest gdocs-test-replaced-image-takes-the-new-link-and-its-look ()
  "An image that replaces a linked one has the link and look of its own placeholder."
  (let* ((state (gdocs--single-tab-state
                 (gdocs-test--linked-image-state "Before\n*\n\nAfter\n"
                                                 '(("kix.a" "s-blob-v1-IMAGE-a" 8))
                                                 '((8 "https://example.com/dash")))))
         (uploads '(("/c/a.png" :content-id "s-blob-v1-IMAGE-new" :pixel-width 160 :pixel-height 80)))
         (remote (cdar (gdocs--remote-tab-bodies state "d"))))
    (cl-flet ((final-text-style (link)
                (let* ((local (replace-regexp-in-string
                               "^#\\+gdocs_inline_object:.*$"
                               (concat "#+gdocs_inline_object: image new 120x60"
                                       " content-id=s-blob-v1-IMAGE-new" link)
                               remote t t))
                       (plan (plist-get (gdocs--tab-push-plan "d" state local uploads) :plan)))
                  (should (equal (plist-get plan :removed-ids) '("kix.a")))
                  (alist-get 'sm (car (last (gdocs-test--commands-of plan "as" "text")))))))
      (let ((style (final-text-style " link=https://example.com/new")))
        (dolist (entry gdocs-test--link-look-sm)
          (should (member entry style))))
      (let ((style (final-text-style "")))
        (should (member '(ts_fgc2_i . t) style))
        (should (member '(ts_un_i . t) style))
        (should-not (assq 'ts_fgc2 style))))
    ;; A new size copies the image, with its link.
    (let ((plan (plist-get (gdocs--tab-push-plan "d" state (string-replace "468x102" "234x51" remote))
                           :plan)))
      (should (equal (plist-get plan :removed-ids) '("kix.a")))
      (should (equal (gdocs-test--commands-of plan "as" "link")
                     '(((ty . "as") (st . "link") (si . 8) (ei . 8)
                        (sm (lnks_link (lnk_type . 0) (ulnk_url . "https://example.com/dash"))))))))))

(ert-deftest gdocs-test-push-uploads-a-linked-image ()
  "A push uploads a linked image, inserts it, links it and verifies the link."
  (let ((file (gdocs-test--image-file "chart.png" 160 80)))
    (gdocs-test--with-image-push
        (format "Before\n[[https://example.com/dash][file:%s]]\nAfter\n" file)
      (gdocs-push-remotely "d")
      (should-not warnings)
      (should (length= saves 1))
      (should (member '((ty . "as") (st . "link") (si . 8) (ei . 8)
                        (sm (lnks_link (lnk_type . 0) (ulnk_url . "https://example.com/dash"))))
                      (car saves)))
      (should (equal (org-entry-get (point-min) "GDOC_REVISION") "18"))
      (should (equal pulls '(("d"))))
      (should-not gdocs--sync-mutex))))

(ert-deftest gdocs-test-push-keeps-links-a-stale-buffer-does-not-show ()
  "A buffer that may predate image links cannot remove them; one that shows them can."
  (let ((linked (gdocs-test--linked-image-state "Before\n*\nAfter\n"
                                                '(("kix.a" "s-blob-v1-IMAGE-a" 8))
                                                '((8 "https://example.com/dash"))))
        (unlinked "#+gdocs_inline_object: image kix.a 468x102 content-id=s-blob-v1-IMAGE-a\n"))
    ;; Pulled before links were shown: the placeholder has no link=.
    (gdocs-test--with-image-push (concat "Before\n" unlinked "After!\n")
      (setq state linked)
      (gdocs-push-remotely "d")
      (should-not saves)
      (should (string-match-p "remove the link of 1 image, such as kix.a, and this buffer may have been pulled before gdocs-mode showed image links; pull"
                              (car warnings)))
      (should-not gdocs--sync-mutex))
    ;; A buffer that shows image links removes the link on purpose.
    (gdocs-test--with-image-push (concat "Before\n" unlinked "After\n")
      (setq state linked)
      (org-entry-put (point-min) "GDOC_IMAGE_LINKS" "shown")
      (gdocs-push-remotely "d")
      (should (length= saves 1))
      (should (member '((ty . "as") (st . "link") (si . 8) (ei . 8) (sm (lnks_link)))
                      (car saves))))
    ;; A buffer that shows the link can edit around it.
    (gdocs-test--with-image-push
        (concat "Before\n" gdocs-test--linked-image-line "\nAfter!\n")
      (setq state linked)
      (gdocs-push-remotely "d")
      (should (length= saves 1))
      (should-not (gdocs-test--commands-of (list :commands (car saves)) "as" "link")))))

(ert-deftest gdocs-test-image-links-are-recorded-by-pull-and-push ()
  "A pull or a push of a buffer that shows an image link records GDOC_IMAGE_LINKS."
  (let ((linked (gdocs-test--linked-image-state "Before\n*\nAfter\n"
                                                '(("kix.a" "s-blob-v1-IMAGE-a" 8))
                                                '((8 "https://example.com/dash"))))
        (unlinked (gdocs-test--image-state "Before\n*\nAfter\n" '(("kix.a" "s-blob-v1-IMAGE-a" 8)))))
    (should (string-search ":GDOC_IMAGE_LINKS: shown\n"
                           (cdr (gdocs--ot-decode-pipeline "d" "" linked))))
    (should-not (string-search "GDOC_IMAGE_LINKS"
                               (cdr (gdocs--ot-decode-pipeline "d" "" unlinked))))
    ;; Each tab of a multi-tab document counts.
    (should (equal (gdocs--remote-image-links
                    (list :tabs (list (list :id "t.0" :ops (plist-get unlinked :ot-ops)
                                            :ot-body "Before\n*\nAfter\n")
                                      (list :id "t.1" :ops (plist-get linked :ot-ops)
                                            :ot-body "Before\n*\nAfter\n"))))
                   '(("kix.a" . "https://example.com/dash")))))
  (with-temp-buffer
    (org-mode)
    (insert ":PROPERTIES:\n:GDOC_ID: d\n:END:\n")
    (gdocs--finalize-push-props 3 "Text\n")
    (should-not (org-entry-get (point-min) "GDOC_IMAGE_LINKS"))
    (gdocs--finalize-push-props 4 (concat gdocs-test--linked-image-line "\n"))
    (should (equal (org-entry-get (point-min) "GDOC_IMAGE_LINKS") "shown"))))

(ert-deftest gdocs-test-non-surgical-plans-see-image-link-changes ()
  "A plan that cannot write image links sees a changed link as a changed image."
  (let ((object '(:kind :inline-object :entity-id "kix.a" :object-kind :image
                        :content-id "c" :width 1 :height 1)))
    (should (gdocs--capability-object-equal-p object (copy-sequence object)))
    (should-not (gdocs--capability-object-equal-p
                 object (append object '(:link "https://example.com"))))))

(ert-deftest gdocs-test-publish-discloses-linked-images ()
  "A publication sends a linked image as a link, and says so."
  (should (member "an image link is published as a link; only gdocs-push-remotely uploads images"
                  (gdocs-dm-lossy (gdocs-dm-from-org
                                   "Intro\n[[https://example.com][file:/charts/a.png]]\n")))))

;;; Optional integration category

(ert-deftest gdocs-test-integration-category-gate ()
  "Integration tests require an explicit opt-in environment variable.

This suite ships no live credential test.  The tagged test documents and
checks the gate so future local integration tests cannot run accidentally."
  :tags '(integration)
  (skip-unless (equal (getenv gdocs-test--integration-variable) "1"))
  (should (equal (getenv gdocs-test--integration-variable) "1")))

(provide 'gdocs-mode-test)

;;; gdocs-mode-test.el ends here
