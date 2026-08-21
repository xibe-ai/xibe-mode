;;; zenith-install.el --- Fetch + manage Zenith's own agentty binary  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Zenith is self-contained: rather than depend on the user having `agentty' on
;; PATH, it downloads and manages its OWN pinned agentty binary under
;; `zenith-agentty-install-dir'.  The binary is fetched from agentty's GitHub
;; releases (the same per-platform assets that back the ACP registry), verified
;; against the release SHA256SUMS, and made executable.
;;
;; Everything here is standard Emacs (`url', `secure-hash') -- no shell tools,
;; no external Elisp deps.

;;; Code:

(require 'url)
(require 'cl-lib)

(defcustom zenith-agentty-version "0.3.0"
  "Pinned agentty version Zenith installs.  A reproducible default; bump to
upgrade (or use \\[zenith-agentty-update])."
  :type 'string :group 'zenith)

(defcustom zenith-agentty-repo "1ay1/agentty"
  "GitHub owner/repo agentty releases come from."
  :type 'string :group 'zenith)

(defcustom zenith-agentty-install-dir
  (expand-file-name "zenith/bin" user-emacs-directory)
  "Directory holding Zenith's managed agentty binary."
  :type 'directory :group 'zenith)

(defcustom zenith-agentty-verify t
  "When non-nil, verify the downloaded binary against the release SHA256SUMS."
  :type 'boolean :group 'zenith)

;;;; platform -----------------------------------------------------------------

(defun zenith-install--arch ()
  "Normalized CPU arch string: \"aarch64\" or \"x86_64\"."
  (let ((cfg (downcase system-configuration)))
    (cond
     ((string-match-p "\\(aarch64\\|arm64\\)" cfg) "aarch64")
     ((string-match-p "\\(x86_64\\|amd64\\)" cfg) "x86_64")
     (t "x86_64"))))                    ; sane default

(defun zenith-install--asset-name ()
  "The agentty release asset name for THIS platform.
Mirrors src/util/update.cpp::platform_asset() in agentty."
  (let ((arch (zenith-install--arch)))
    (pcase system-type
      ('gnu/linux
       (if (equal arch "aarch64") "agentty-linux-aarch64" "agentty-linux-x86_64"))
      ('darwin
       (if (equal arch "aarch64") "agentty-macos-arm64" "agentty-macos-x86_64"))
      ((or 'windows-nt 'cygwin) "agentty-windows-x86_64.exe")
      (_ (error "Zenith: unsupported platform %s/%s" system-type arch)))))

(defun zenith-install--binary-path ()
  "Absolute path of the managed binary for the pinned version."
  (expand-file-name
   (format "agentty-%s-%s" zenith-agentty-version (zenith-install--asset-name))
   zenith-agentty-install-dir))

(defun zenith-install--release-url (asset)
  "GitHub release download URL for ASSET at the pinned version."
  (format "https://github.com/%s/releases/download/v%s/%s"
          zenith-agentty-repo zenith-agentty-version asset))

;;;; download + verify --------------------------------------------------------

(defun zenith-install--fetch (url dest)
  "Download URL to DEST (following redirects).  Signals on HTTP error."
  (let ((buf (url-retrieve-synchronously url t t 60)))
    (unless buf (error "Zenith: no response from %s" url))
    (unwind-protect
        (with-current-buffer buf
          (goto-char (point-min))
          ;; status line: "HTTP/1.1 200 OK" (url already followed 3xx)
          (unless (re-search-forward "\\`HTTP/[0-9.]+ 2" nil t)
            (goto-char (point-min))
            (let ((line (buffer-substring (point) (line-end-position))))
              (error "Zenith: download failed: %s" line)))
          ;; body starts after the blank line
          (re-search-forward "\r?\n\r?\n" nil t)
          (let ((coding-system-for-write 'binary))
            (write-region (point) (point-max) dest nil 'silent)))
      (kill-buffer buf))))

(defun zenith-install--expected-sha (asset)
  "Fetch the release SHA256SUMS and return the hex digest for ASSET, or nil."
  (let ((buf (ignore-errors
               (url-retrieve-synchronously
                (zenith-install--release-url "SHA256SUMS") t t 30))))
    (when buf
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (when (re-search-forward
                   (format "^\\([0-9a-fA-F]\\{64\\}\\)[ *]+%s$"
                           (regexp-quote asset))
                   nil t)
              (downcase (match-string 1))))
        (kill-buffer buf)))))

(defun zenith-install--sha256 (file)
  "Lowercase hex SHA-256 of FILE."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (let ((coding-system-for-read 'binary))
      (insert-file-contents-literally file))
    (secure-hash 'sha256 (current-buffer))))

;;;; public -------------------------------------------------------------------

;;;###autoload
(defun zenith-agentty-installed-p ()
  "Non-nil when the pinned agentty binary is present + executable."
  (let ((p (zenith-install--binary-path)))
    (and (file-exists-p p) (file-executable-p p) p)))

;;;###autoload
(defun zenith-install-agentty (&optional force)
  "Download + verify Zenith's pinned agentty binary.  With FORCE, re-download.
Returns the binary path."
  (interactive "P")
  (let* ((asset (zenith-install--asset-name))
         (dest  (zenith-install--binary-path)))
    (if (and (not force) (zenith-agentty-installed-p))
        (progn
          (message "Zenith: agentty %s already installed at %s"
                   zenith-agentty-version dest)
          dest)
      (make-directory zenith-agentty-install-dir t)
      (let ((tmp (concat dest ".part")))
        (message "Zenith: downloading agentty %s (%s)…" zenith-agentty-version asset)
        (zenith-install--fetch (zenith-install--release-url asset) tmp)
        (when zenith-agentty-verify
          (let ((want (zenith-install--expected-sha asset))
                (got  (zenith-install--sha256 tmp)))
            (when (and want (not (equal want got)))
              (delete-file tmp)
              (error "Zenith: checksum mismatch for %s (want %s, got %s)"
                     asset want got))
            (unless want
              (message "Zenith: WARNING no SHA256SUMS entry for %s; skipping verify"
                       asset))))
        (rename-file tmp dest t)
        (unless (memq system-type '(windows-nt cygwin))
          (set-file-modes dest #o755))
        (message "Zenith: installed agentty %s → %s" zenith-agentty-version dest)
        dest))))

;;;###autoload
(defun zenith-agentty-update ()
  "Re-download the pinned agentty (after bumping `zenith-agentty-version')."
  (interactive)
  (zenith-install-agentty t))

;;;###autoload
(defun zenith-which-agentty ()
  "Report which agentty Zenith will run."
  (interactive)
  (message "Zenith agentty: %s"
           (or (zenith-agentty-installed-p)
               (executable-find "agentty")
               "none installed (M-x zenith-install-agentty)")))

(provide 'zenith-install)
;;; zenith-install.el ends here
