#!/bin/bash
# shellcheck disable=SC2154,SC1090

set -e          # Exit immediately if a command exits with a non-zero status.
set -o pipefail # Return value of a pipeline is the value of the last command to exit with a non-zero status
set -u          # Treat unset variables as an error

# This script downloads, installs, and configures DNS-collector on a Raspberry Pi. This script is tested on Debian/Raspbian ARM64.

# --- Assumptions ---
#  - A Debian/Raspbian Bullseye system is used.
#  - Unbound is installed using the 'unbound' package from the Debian/Raspbian repository.
#  - Unbound must be configured to output DNSTap to /run/unbound/dnstap.sock.
#  - DNS-collector is configured to log unbound DNS queries to /var/log/dns-collector/dns-collector.log.

# It attempts to download a pre-built binary first, then falls back to building from source if necessary.
# --- Version History ---
# 2025-05-15 - Created initial robust version with fallback and dependency installation.
# 2025-05-16 -
#   - Added root check, sudo re-execution, and version tracking.
#   - Refined sudo usage internally after root check.
#   - Standardized more informational output to stderr.
# 2025-05-17 -
#   - Added default config creation in $INSTALL_DIR.
#   - Updated log file path to /var/log/dns-collector/dns-collector.log and ensured permissions for TARGET_USER.
#   - Added systemd service file creation and enablement.
#   - Refined systemd service for PID file handling using RuntimeDirectory.
#   - Changed config file location to /etc/dns-collector/config.yml.
#   - Implemented precise primary group detection for systemd service Group= directive.
#   - Corrected minor error in create_default_config file existence check.
# 2025-05-29 - Ensured ReadOnlyPaths in systemd service correctly points to /etc/dns-collector/config.yml.
# 2025-05-30 - Code review only: Verified shellcheck SC2016 and SC2155 compliance. No functional changes.
# 2025-06-03 -
#   - Corrected Unbound tmpfiles GID to 'unbound' (applied review feedback).
#   - Refined systemd service paths (more specific ReadOnlyPaths, log ReadWritePaths to parent directory).
#   - Added -L to wget calls in Go installation to follow redirects.
#   - Added post-installation check for DNSTap socket permissions and guidance.
# 2025-06-04 -
#   - Configured dns-collector to create DNSTap socket with group 'unbound' and mode '0660' for proper Unbound write access.
#   - Added DNS-collector configuration validation step using '-test-config' before service setup.
# 2025-06-05 -
#   - Removed unsupported socket-group/mode from default config (DNSTap collector); socket permissions now rely on 'unbound' user ownership.
#   - Removed automatic TARGET_USER creation/modification; 'unbound' user must now exist and be configured.
#   - Added timeout to config validation (uses 'coreutils') to prevent hangs.
#   - Ensured PID directory exists with correct permissions before running config validation.
#   - Added explicit writability check for PID directory by TARGET_USER before config validation.
# 2025-06-06 -
#   - Replaced `echo -e` with `printf "%b\n"` for colored output for improved portability.
#   - Enhanced backup timestamp generation with PID and random suffix for uniqueness.
#   - Replaced `systemctl list-unit-files | grep -q` check for unbound.service with `systemctl is-enabled --quiet`.
# 2025-06-16 -
#   - Added log_color function for color handling to ensure consistent output.
#   - Replaced 'printf' with 'log_color' for all output messages to ensure color consistency.
# --- End Version History ---

# --- Configuration ---
INSTALL_DIR="/usr/local/bin"                             # Where the dnscollector binary will be moved
GO_VERSION="1.22.2"                                      # Go version to install if building from source (check golang.org/dl for updates)
TARGET_USER="unbound"                                    # The user dns-collector will be configured to run as
CONFIG_FILE_PATH="/etc/dns-collector/config.yml"         # dnscollector configuration file path
LOG_FILE_PATH="/var/log/dns-collector/dns-collector.log" # Consistent log file path
LOG_FILE_DIR="/var/log/dns-collector"                    # Consistent log directory path
DNSTAP_SOCKET_PATH="/run/unbound/dnstap.sock"            # Consistent DNSTap socket path
DNSTAP_SOCKET_DIR="/run/unbound"                         # Directory for the DNSTap socket

APT_UPDATED=0 # Flag to ensure apt update runs only once if needed

# --- Color Handling ---
# Check for --no-color flag first
if [[ "$*" =~ "--no-color" ]]; then
  USE_COLOR=false
elif command -v tput >/dev/null 2>&1 && [[ $(tput colors) -ge 8 ]]; then
  USE_COLOR=true
else
  USE_COLOR=false
fi

if [ "$USE_COLOR" = true ]; then
  RESET='\033[0m'
  RED='\033[0;31m'
  GREEN='\033[0;32m'
  YELLOW='\033[0;33m'
  BLUE='\033[0;34m'
  MAGENTA='\033[0;35m'
  CYAN='\033[0;36m'
else
  RESET='' RED='' GREEN='' YELLOW='' BLUE='' MAGENTA='' CYAN=''
fi
# --- End Color Handling ---

# --- Temporary directories ---
TMP_DOWNLOAD_DIR="" # Will be set by mktemp
TMP_EXTRACT_DIR=""  # Will be set by mktemp
TMP_BUILD_DIR=""    # Will be set by mktemp
TEMP_JSON_BODY=""   # Will be set by mktemp for GitHub API response
# --- End Temporary directories ---

# --- Functions ---

# --- Logging/Output Function ---
log_color() {
  local color_code="$1"
  local message="$2"
  if [ "$USE_COLOR" = true ]; then
    printf "%b%s%b\n" "$color_code" "$message" "$RESET" >&2
  else
    printf "%s\n" "$message" >&2
  fi
}
# --- End Logging/Output Function ---

cleanup() {
  log_color "$YELLOW" "Cleaning up temporary files..."
  # Check if variables are non-empty before attempting removal
  [ -n "$TMP_DOWNLOAD_DIR" ] && [[ "$TMP_DOWNLOAD_DIR" == "${TMPDIR:-/tmp}"/dnscollector_dl.* ]] && rm -rf -- "$TMP_DOWNLOAD_DIR"
  [ -n "$TMP_EXTRACT_DIR" ] && [[ "$TMP_EXTRACT_DIR" == "${TMPDIR:-/tmp}"/dnscollector_ext.* ]] && rm -rf -- "$TMP_EXTRACT_DIR"
  [ -n "$TMP_BUILD_DIR" ] && [[ "$TMP_BUILD_DIR" == "${TMPDIR:-/tmp}"/dnscollector_build.* ]] && rm -rf -- "$TMP_BUILD_DIR"
  [ -n "$TEMP_JSON_BODY" ] && [[ "$TEMP_JSON_BODY" == "${TMPDIR:-/tmp}"/dnscollector_api.* ]] && rm -f -- "$TEMP_JSON_BODY"
}
trap cleanup EXIT INT TERM SIGHUP ERR

check_path_permissions() {
  local path_to_check="$1"
  local path_description="$2"
  local is_dir_only="${3:-false}" # If true, path_to_check is a directory itself

  local dir_to_check
  if [[ "$is_dir_only" == true ]]; then
    dir_to_check="$path_to_check"
  else
    dir_to_check=$(dirname "$path_to_check")
  fi

  # If the target directory (e.g., /etc/dns-collector) doesn't exist,
  # check if its parent (e.g., /etc) exists and is writable.
  if [[ ! -d "$dir_to_check" ]]; then
    local parent_of_dir
    parent_of_dir=$(dirname "$dir_to_check")
    # Ensure the parent directory itself exists and is writable
    if [[ ! -d "$parent_of_dir" ]] || [[ ! -w "$parent_of_dir" ]]; then
      log_color "$RED" "Error: The parent directory '$parent_of_dir' (needed to create '$dir_to_check' for $path_description) does not exist. This is unexpected for a root user."
      exit 1
    fi
    log_color "$GREEN" "Parent directory '$parent_of_dir' for $path_description exists and is writable. '$dir_to_check' can be created."
  else
    # If dir_to_check (e.g., /etc/dns-collector) already exists, ensure it's writable by root.
    if [[ ! -w "$dir_to_check" ]]; then
      log_color "$RED" "Error: The directory '$dir_to_check' for $path_description exists but is not writable by the current user (root)."
      log_color "$RED" "Please check permissions."
      exit 1
    fi
    log_color "$GREEN" "Directory '$dir_to_check' for $path_description exists or can be created and is writable."
  fi
}

check_unbound_tmpfiles() {
  local tmpfiles_path="/etc/tmpfiles.d/unbound.conf"
  # Pattern to match problematic lines: optional leading space, d /run/unbound <mode> unbound unbound -
  local recommended_line="d /run/unbound 0775 unbound unbound -"                                                                         # Recommended line for unbound:unbound ownership and 0775 mode
  local correct_line_pattern="^[[:space:]]*d[[:space:]]+/run/unbound[[:space:]]+0775[[:space:]]+unbound[[:space:]]+unbound[[:space:]]+-" # Pattern for the exact recommended line

  log_color "$MAGENTA" "Checking Unbound tmpfiles configuration for /run/unbound permissions..."

  if [[ ! -f "$tmpfiles_path" ]]; then
    log_color "$YELLOW" "Warning: Unbound tmpfiles configuration file '$tmpfiles_path' not found."
    log_color "$MAGENTA" "Creating a minimal '$tmpfiles_path' to ensure '$DNSTAP_SOCKET_DIR' is owned by unbound:unbound with mode 0775..."
    # Ensure the parent directory for tmpfiles_path exists
    local tmpfiles_parent_dir # Declare
    tmpfiles_parent_dir=$(dirname "$tmpfiles_path")
    if [[ ! -d "$tmpfiles_parent_dir" ]]; then
      log_color "$CYAN" "Directory '$tmpfiles_parent_dir' does not exist. Creating it with mode 0755..."
      install -d -m 0755 "$tmpfiles_parent_dir" || {
        log_color "$RED" "Error: Failed to create directory '$tmpfiles_parent_dir'."
        return 1
      }
    fi
    # Create the file with the recommended settings
    # This script runs as root, so it should have permission to create this file.
    if ! cat <<EOF >"$tmpfiles_path"; then
# Type Path            Mode UID      GID      Age Argument
d /run/unbound 0775 unbound unbound -
EOF
      # This block executes if cat fails
      log_color "$RED" "Error: Failed to create '$tmpfiles_path'. Please check permissions for /etc/tmpfiles.d/. Or disk space."
      return 1 # Indicate failure
    fi
    # If we reach here, cat succeeded
    log_color "$GREEN" "Successfully created '$tmpfiles_path' with recommended settings."

    # Immediately apply the newly created tmpfiles configuration
    log_color "$MAGENTA" "Applying the newly created unbound tmpfiles configuration for /run/unbound..."
    if systemd-tmpfiles --create "$tmpfiles_path"; then
      log_color "$GREEN" "/run/unbound now exists with correct mode/ownership."
    else
      log_color "$YELLOW" "Warning: 'systemd-tmpfiles --create' failed after creating '$tmpfiles_path'. You may need to run it manually later."
    fi
  fi

  # Check if the file contains the correct line for /run/unbound
  # Use grep -q to check for existence without printing output
  if grep -Eq "^[[:space:]]*d[[:space:]]+/run/unbound[[:space:]]+0775[[:space:]]+unbound[[:space:]]+unbound[[:space:]]+-" "$tmpfiles_path"; then
    log_color "$GREEN" "Unbound tmpfiles configuration for /run/unbound is correct (matches recommended pattern) in '$tmpfiles_path'."
  else
    # If the correct line is not found, check if *any* line for /run/unbound exists
    local existing_unbound_line
    existing_unbound_line=$(grep -E "^[[:space:]]*d[[:space:]]+/run/unbound" "$tmpfiles_path" | head -n 1)

    if [[ -z "$existing_unbound_line" ]]; then
      # No line for /run/unbound exists, which is not ideal but not necessarily an error if unbound manages it differently
      log_color "$YELLOW" "Warning: No line starting with 'd /run/unbound' found in '$tmpfiles_path'."
      log_color "$YELLOW" "Ensure that the directory '$DNSTAP_SOCKET_DIR' ($DNSTAP_SOCKET_DIR) is created with appropriate permissions for the 'unbound' user by Unbound or other means."
      # We won't attempt to fix if no line exists, as it might interfere with Unbound's own setup.
      # The post-installation check will verify the actual directory ownership.
    else
      # A line exists, but it doesn't match the correct pattern. Attempt to fix it.
      log_color "$YELLOW" "Detected incorrect Unbound tmpfiles configuration for /run/unbound in '$tmpfiles_path'."
      log_color "$YELLOW" "Existing line: '${existing_unbound_line}'"
      log_color "$YELLOW" "Recommended line: '${recommended_line}'"
      log_color "$MAGENTA" "Attempting to automatically fix '$tmpfiles_path' by replacing the line(s) for /run/unbound with the recommended one..."

      # Use sed to replace any line starting with 'd /run/unbound' with the recommended one
      # -i modifies the file in place. -E enables Extended Regular Expressions (ERE).
      # The 'g' flag at the end of the 's' command ensures all matching lines are replaced,
      # although typically there should only be one such line.
      if sed -E -i "s|^[[:space:]]*d[[:space:]]+/run/unbound.*$|${recommended_line}|g" "$tmpfiles_path"; then
        log_color "$GREEN" "Attempted to update '$tmpfiles_path'. Verifying change..."
        # Verify that the file now contains the correct line
        if grep -Eq "$correct_line_pattern" "$tmpfiles_path"; then
          log_color "$GREEN" "Successfully updated and verified '$tmpfiles_path'."
          log_color "$YELLOW" "Note: The changes to '/run/unbound' permissions will take effect after running 'systemd-tmpfiles --create' (done by this script) and restarting Unbound."
          # Immediately apply the corrected tmpfiles configuration to fix /run/unbound permissions now if it exists
          log_color "$CYAN" "Applying the corrected unbound tmpfiles configuration for /run/unbound..."
          if systemd-tmpfiles --create "$tmpfiles_path"; then
            log_color "$GREEN" "/run/unbound ownership/mode corrected."
          else
            log_color "$YELLOW" "Warning: Could not re-apply tmpfiles after sed fix. You may need to restart Unbound manually for the directory permissions to update."
          fi
        else
          log_color "$RED" "Error: Automatic update of '$tmpfiles_path' appears to have failed verification."
          log_color "$RED" "The file content does not match the expected pattern after sed. Please manually edit the file and ensure the line starting with 'd /run/unbound' is:"
          log_color "$CYAN" "${recommended_line}"
        fi
      else
        log_color "$RED" "Error: Failed to automatically update '$tmpfiles_path'. Please manually edit the file and follow the instructions below."
        log_color "$CYAN" "${recommended_line}"
      fi
    fi
  fi

  # Always perform a check of the actual directory ownership after tmpfiles processing
  if [[ ! -d "$DNSTAP_SOCKET_DIR" ]]; then
    log_color "$YELLOW" "Warning: Directory '$DNSTAP_SOCKET_DIR' does not exist even after tmpfiles processing."
    log_color "$YELLOW" "This may indicate an issue with systemd-tmpfiles or the configuration. Manual check recommended."
    return 0 # Not an error, just a warning/info
  else
    local actual_perms actual_owner actual_group
    # Get permissions (octal), owner, and group
    read -r actual_perms actual_owner actual_group < <(stat -c "%a %U %G" "$DNSTAP_SOCKET_DIR" 2>/dev/null)

    if [[ -z "$actual_perms" ]]; then
      log_color "$YELLOW" "Warning: Could not retrieve status for directory '$DNSTAP_SOCKET_DIR' using stat."
    else
      local expected_perms="775" # drwxrwxr-x
      if [[ "$actual_owner" == "unbound" && "$actual_group" == "unbound" && "$actual_perms" == "$expected_perms" ]]; then
        log_color "$GREEN" "Actual directory '$DNSTAP_SOCKET_DIR' has correct ownership (unbound:unbound) and permissions ($actual_perms)."
      else
        [[ "$actual_owner" != "unbound" || "$actual_group" != "unbound" ]] &&
          log_color "$YELLOW" "Warning: Actual directory '$DNSTAP_SOCKET_DIR' is owned by $actual_owner:$actual_group (expected unbound:unbound)."
        [[ "$actual_perms" != "$expected_perms" ]] &&
          log_color "$YELLOW" "Warning: Actual directory '$DNSTAP_SOCKET_DIR' has permissions $actual_perms (expected $expected_perms - drwxrwxr-x)."
        log_color "$YELLOW" "This may prevent Unbound or dns-collector from operating correctly. Ensure tmpfiles.d configuration is applied."
      fi
    fi
  fi
}

check_arch() {
  local arch
  arch=$(uname -m)
  case "$arch" in
    armv6l)
      printf "%s\n" "armv6l"
      ;;
    armv7l)
      printf "%s\n" "armv7l" # Often compatible with armv6l binaries for Go
      ;;
    aarch64)
      printf "%s\n" "arm64"
      ;;
    *)
      printf "%s\n" "unsupported"
      ;;
  esac
}

install_package() {
  local pkg_name="$1"
  local pkg_command="${2:-$pkg_name}" # Optional second argument for the command to check

  if ! command -v "$pkg_command" &>/dev/null; then
    log_color "$YELLOW" "$pkg_name not found. Installing $pkg_name..."
    if [ "$APT_UPDATED" -eq 0 ]; then
      log_color "$CYAN" "Running apt update..."
      DEBIAN_FRONTEND=noninteractive apt update -y >&2
      APT_UPDATED=1
    fi
    DEBIAN_FRONTEND=noninteractive apt install -y "$pkg_name" >&2
    if ! command -v "$pkg_command" &>/dev/null; then
      log_color "$RED" "Failed to install $pkg_name. Exiting."
      exit 1
    fi
    log_color "$GREEN" "$pkg_name installed successfully."
  else
    log_color "$GREEN" "$pkg_name is already installed."
  fi
}

verify_go_checksum() {
  local go_tar_path="$1"
  local checksum_path="$2"
  local go_tar_filename
  go_tar_filename=$(basename "$go_tar_path")

  log_color "$CYAN" "Verifying Go tarball checksum for $go_tar_filename..."

  if [ ! -s "$checksum_path" ]; then
    log_color "$RED" "Error: Go checksum file '$checksum_path' is missing or empty. Cannot verify tarball integrity."
    return 1
  fi

  local expected_checksum
  expected_checksum=$(cat "$checksum_path" 2>/dev/null)
  if [ -z "$expected_checksum" ]; then
    log_color "$RED" "Error: Failed to read expected checksum from '$checksum_path'. File might be unreadable or empty."
    return 1
  fi

  # The checksum file from golang.org contains only the hash, not the filename.
  # We need to format it for 'sha256sum -c'.
  # Use printf for robust formatting and --status for silent success.
  # The 'cd "$(dirname "$go_tar_path")"' is crucial so sha256sum looks for the tarball in the correct directory.
  if ! (cd "$(dirname "$go_tar_path")" && printf "%s  %s\n" "$expected_checksum" "$go_tar_filename" | sha256sum -c --status -); then
    log_color "$RED" "Go tarball checksum verification FAILED for '$go_tar_filename'. The downloaded file may be corrupted or tampered with."
    log_color "$RED" "Please check $go_tar_path and $checksum_path manually or try downloading again."
    return 1 # Indicate failure
  fi
  log_color "$GREEN" "Go tarball checksum verified successfully."
  return 0 # Success
}

install_go() {
  local arch_go="$1"

  if command -v go &>/dev/null && [[ "$(go version)" == *"$GO_VERSION"* ]]; then
    log_color "$GREEN" "Go version $GO_VERSION is already installed."
    return 0
  fi
  log_color "$YELLOW" "Installing Go may take several seconds to minutes depending on your system speed and internet connection."
  log_color "$CYAN" "Installing Go $GO_VERSION for $arch_go..."
  local go_tar="go${GO_VERSION}.linux-${arch_go}.tar.gz"
  local go_url="https://golang.org/dl/${go_tar}"
  local go_download_path="$TMP_DOWNLOAD_DIR/$go_tar"
  local go_checksum_url="${go_url}.sha256"
  local go_checksum_path="$TMP_DOWNLOAD_DIR/${go_tar}.sha256"

  install_package "wget"
  install_package "coreutils" "sha256sum" # Ensure coreutils (which provides sha256sum) is available

  log_color "$CYAN" "Downloading Go from $go_url..."
  if ! wget -q -L --show-progress "$go_url" -O "$go_download_path"; then
    log_color "$RED" "Failed to download Go tarball from $go_url."
    return 1
  fi
  if [ ! -s "$go_download_path" ]; then # Check if file exists and is not empty
    log_color "$RED" "Go tarball download failed or the file is empty at $go_download_path. Aborting."
    return 1
  fi
  log_color "$CYAN" "Downloading Go checksum from $go_checksum_url..."
  # Use a temporary variable to capture wget's output and exit status for the checksum
  local wget_checksum_output
  local wget_checksum_status
  # Capture both stdout/stderr and exit status. --server-response for server response, -O for output file.
  # We expect a 200 OK. A 404 Not Found would be a common failure.
  if ! wget_checksum_output=$(wget -L --server-response --quiet "$go_checksum_url" -O "$go_checksum_path" 2>&1); then
    wget_checksum_status=$? # wget failed, capture status
    log_color "$RED" "Failed to download Go checksum file from $go_checksum_url. wget exit status: $wget_checksum_status."
    log_color "$RED" "wget output: $wget_checksum_output"
    return 1
  fi
  if [ ! -s "$go_checksum_path" ]; then # Check if file exists and is not empty
    log_color "$RED" "Go checksum file download failed or the file is empty at $go_checksum_path. Aborting."
    # It's important to have the checksum file to verify the tarball
    rm -f "$go_download_path" # Clean up the potentially bad tarball
    return 1
  fi

  # Use the new function to verify the checksum
  if ! verify_go_checksum "$go_download_path" "$go_checksum_path"; then
    return 1 # Indicate failure
  fi

  # Any previous Go installation will be removed, and the new version will be installed.
  log_color "$YELLOW" "This script will remove any existing Go installation from /usr/local/go and install version $GO_VERSION."
  if [ -d "/usr/local/go" ]; then
    local backup_timestamp
    backup_timestamp=$(date +%Y%m%d%H%M%S) # SC2155 addressed for date
    # SC2140 addressed by using "$$.${RANDOM}" for clarity and to satisfy shellcheck style.
    local backup_dir="/usr/local/go.backup.${backup_timestamp}-$$.${RANDOM}"
    log_color "$YELLOW" "Backing up existing Go installation to '$backup_dir'..."
    mv "/usr/local/go" "$backup_dir" || log_color "$YELLOW" "Warning: Failed to backup existing Go installation from /usr/local/go to '$backup_dir'. Proceeding with installation."
  fi
  tar -C /usr/local -xzf "$go_download_path"

  # Set system-wide Go PATH via /etc/profile.d/
  # This ensures Go is available to all users after their next login.
  local go_profile_script="/etc/profile.d/golang_path.sh" # Using a more specific name
  log_color "$CYAN" "Setting system-wide Go PATH in $go_profile_script..."
  # Use escaped $PATH so it's evaluated at login time by the user's shell
  # SC2016: Expressions don't expand in single quotes. This is intentional here.
  # We want the literal string '$PATH' written to the file, so it's expanded
  # when the profile script is sourced by the user, not when this script runs.
  # To explicitly satisfy shellcheck if desired, one could use:
  # echo "export PATH=\$PATH:/usr/local/go/bin" > "$go_profile_script"
  # shellcheck disable=SC2016
  echo 'export PATH=$PATH:/usr/local/go/bin' >"$go_profile_script"
  chmod +x "$go_profile_script" # Make it executable, standard for profile.d scripts
  log_color "$GREEN" "Go installed successfully. System-wide PATH configured in $go_profile_script."
  log_color "$GREEN" "Users will need to open a new terminal session for this change to take effect."
  log_color "$YELLOW" "For the current script execution, Go PATH is being set temporarily."

  # Export PATH for the current script session (running as root) to use Go immediately for building.
  export PATH=$PATH:/usr/local/go/bin
  # GOPATH is generally user-specific for development. For building with Go modules,
  # setting it system-wide or even for the root build session is often not strictly necessary.
}

confirm_fallback() {
  local prompt
  prompt=$(printf "%bFallback to building from source? This may take some time and install Go/Git. (y/N): %b" "$YELLOW" "${RESET}")
  read -r -p "$prompt" response
  case "$response" in
    [yY][eE][sS] | [yY])
      log_color "$CYAN" "Proceeding with building from source..."
      ;;
    *)
      log_color "$YELLOW" "Installation aborted by user."
      exit 0 # User chose not to proceed, not an error in the script itself
      ;;
  esac
}

create_default_config() {
  local actual_config_dir
  actual_config_dir=$(dirname "$CONFIG_FILE_PATH")
  local dirname_status=$?
  if [ $dirname_status -ne 0 ] || [ -z "$actual_config_dir" ] || [ "$actual_config_dir" = "." ]; then
    log_color "$RED" "Error: Could not determine directory for config file from '$CONFIG_FILE_PATH'. 'dirname' failed or returned an unexpected value. Status: $dirname_status"
    exit 1
  fi

  log_color "$CYAN" "Ensuring configuration directory $actual_config_dir exists with permissions 0755..."
  # Use install -d -m to create the directory with specific permissions, ignoring umask
  # 0755: rwx for owner (unbound), r-x for group (unbound), r-x for others
  install -d -m 0755 "$actual_config_dir" || {
    log_color "$RED" "Failed to create configuration directory $actual_config_dir with permissions 0755."
    return 1
  }

  if [ -f "$CONFIG_FILE_PATH" ]; then
    local date_timestamp
    date_timestamp=$(date +%Y%m%d%H%M%S)-$$."$RANDOM"
    local date_status=$?
    local backup_config_file_path # Declare

    if [ $date_status -ne 0 ] || [ -z "$date_timestamp" ]; then
      log_color "$YELLOW" "Warning: 'date' command failed to generate timestamp for backup of $CONFIG_FILE_PATH. Using a generic '.bak' suffix."
      backup_config_file_path="${CONFIG_FILE_PATH}.bak"
    else
      backup_config_file_path="${CONFIG_FILE_PATH}.${date_timestamp}.bak"
    fi
    log_color "$YELLOW" "Warning: Configuration file $CONFIG_FILE_PATH already exists."
    log_color "$CYAN" "Backing up existing configuration to $backup_config_file_path..."
    if ! cp "$CONFIG_FILE_PATH" "$backup_config_file_path"; then
      log_color "$RED" "Error: Failed to create backup of $CONFIG_FILE_PATH to $backup_config_file_path. Aborting config creation to prevent data loss."
      return 1 # Indicate failure to create config due to backup issue
    else
      log_color "$GREEN" "Backed up existing configuration to $backup_config_file_path."
    fi
  fi

  log_color "$CYAN" "Creating default configuration file at $CONFIG_FILE_PATH..."
  cat <<EOF >"$CONFIG_FILE_PATH" # Use the global CONFIG_FILE_PATH
# This configuration sets up DNS traffic monitoring through a DNSTap unix socket
# and logs the DNS queries to a local text file.
#
# As a prerequisite, we assume you have a DNS server which supports DNSTap
# (unbound, bind, powerdns, etc) outputting to the specified unix socket.

# If turned on, debug messages are printed in the standard output
global:
  trace:
    # Set to true for detailed DNS-collector operational debugging
    verbose: false # Keep false for production to reduce noise.
  pid-file: "/run/dns-collector/dns-collector.pid" # Path for PID file, managed by systemd RuntimeDirectory
pipelines:
  # Read DNSTap stream from a UNIX socket
  - name: tap_unix
    dnstap:
    # Configure the DNStap collector to listen on a Unix socket
      listen-ip: "" # Leave empty for Unix socket
      listen-port: 0 # Leave as 0 for Unix socket
      sock-path: "$DNSTAP_SOCKET_PATH"
    # Ensure this sock-path matches the DNSTap output socket configured
    # in your DNS server (e.g., Unbound, BIND).
    # Changed to forward to the local file logger
    routing-policy:
      forward: [ log_to_file ]

  # Logs DNS messages to a local text file
  - name: log_to_file
    logfile:
      file-path: "$LOG_FILE_PATH"
      # Ensure the user running dns-collector has write permissions to this path and file.
      # The dns-collector.sh script runs as root, which typically handles this.
      mode: text
      text-format: "timestamp-rfc3339ns identity operation rcode queryip qname qtype latency"
      chan-buffer-size: 0 # 0 might mean no buffering or a small default.
                          # For high-volume environments, a small buffer (e.g., 256 or 512)
                          # can sometimes improve performance by batching writes.
                          # Test to see if this meets your performance needs.
      max-size: 50
      max-files: 5
      max-batch-size: 65536
      flush-interval: 1
      compress: true
EOF
  if [ -f "$CONFIG_FILE_PATH" ]; then
    log_color "$GREEN" "Default configuration file created successfully at $CONFIG_FILE_PATH"
  else
    log_color "$RED" "Failed to create default configuration file at $CONFIG_FILE_PATH"
    return 1 # Indicate failure
  fi
}

create_log_directory_if_needed() {
  local log_dir
  log_dir="$LOG_FILE_DIR" # Use the global variable
  local initial_mode="0755"

  log_color "$CYAN" "Ensuring log directory '$log_dir' exists..."
  # Use install -d -m to create the directory with specific permissions, ignoring umask
  # 0755: rwx for owner (unbound), r-x for group (unbound), r-x for others
  # The log file itself will be owned by TARGET_USER:target_group with 0664
  # The TARGET_USER needs execute permission on the directory to traverse it.
  if [[ ! -d "$log_dir" ]]; then
    log_color "$CYAN" "Log directory '$log_dir' does not exist. Creating with initial mode $initial_mode (owner root:root)..."
    if ! install -d -m "$initial_mode" "$log_dir"; then
      log_color "$RED" "Failed to create log directory '$log_dir' with mode $initial_mode."
      log_color "$RED" "Current permissions of parent directory $(dirname "$log_dir"):"
      ls -ld "$(dirname "$log_dir")" >&2 || true
      return 1 # Exit if we can't ensure the log directory is traversable/writable as needed
    fi
    log_color "$GREEN" "Log directory '$log_dir' created successfully."
  else
    log_color "$GREEN" "Log directory '$log_dir' already exists. Ownership and final mode will be set later if needed."
  fi
  return 0
}

setup_log_and_permissions() {
  local target_group # Will be determined

  create_log_directory_if_needed || return 1 # Ensure log directory exists

  log_color "$CYAN" "Setting up log file and permissions for DNS-collector to run as user '$TARGET_USER'..."

  # Ensure target user exists
  if ! id -u "$TARGET_USER" >/dev/null 2>&1; then
    log_color "$RED" "User '$TARGET_USER' (expected to be 'unbound') does not exist. This script requires the user to exist to set permissions."
    log_color "$RED" "Please ensure the 'unbound' package is installed and its user is correctly set up, or create the user '$TARGET_USER' manually and re-run this script."
    exit 1
  fi

  # Determine target group (primary group of the target user)
  target_group=$(id -gn "$TARGET_USER" 2>/dev/null)
  if [ -z "$target_group" ]; then
    log_color "$RED" "Could not determine primary group for user '$TARGET_USER', even though the user exists. This is unexpected."
    log_color "$RED" "Please check the system's user and group configuration for '$TARGET_USER'."
    exit 1
  fi

  # Set final ownership and permissions for the log directory
  log_color "$CYAN" "Setting final ownership of log directory '$LOG_FILE_DIR' to $TARGET_USER:$target_group..."
  if ! chown "$TARGET_USER:$target_group" "$LOG_FILE_DIR"; then
    log_color "$RED" "Failed to set ownership for log directory '$LOG_FILE_DIR' to $TARGET_USER:$target_group."
    ls -ld "$LOG_FILE_DIR" >&2 || true
    return 1
  fi
  log_color "$CYAN" "Setting final permissions of log directory '$LOG_FILE_DIR' to 0755..."
  if ! chmod 0755 "$LOG_FILE_DIR"; then
    log_color "$RED" "Failed to set permissions 0755 for log directory '$LOG_FILE_DIR'."
    ls -ld "$LOG_FILE_DIR" >&2 || true
    return 1
  fi
  log_color "$GREEN" "Log directory '$LOG_FILE_DIR' ownership and permissions set for $TARGET_USER:$target_group."

  # Create log file if it doesn't exist
  log_color "$CYAN" "Ensuring log file $LOG_FILE_PATH exists..."
  if ! touch "$LOG_FILE_PATH"; then
    log_color "$RED" "Failed to create/touch log file $LOG_FILE_PATH. Check permissions for $(dirname "$LOG_FILE_PATH")."
    log_color "$RED" "Current permissions of directory $(dirname "$LOG_FILE_PATH"):"
    ls -ld "$(dirname "$LOG_FILE_PATH")" >&2 || true
    return 1 # Critical failure
  fi
  log_color "$GREEN" "Log file $LOG_FILE_PATH ensured."

  # Set ownership and permissions for the log file
  log_color "$CYAN" "Setting ownership of $LOG_FILE_PATH to $TARGET_USER:$target_group..."
  if chown "$TARGET_USER:$target_group" "$LOG_FILE_PATH"; then
    log_color "$GREEN" "Ownership of $LOG_FILE_PATH set to $TARGET_USER:$target_group."
    log_color "$CYAN" "Setting permissions for $LOG_FILE_PATH to 664 (rw-rw-r--)..."
    if chmod 664 "$LOG_FILE_PATH"; then
      log_color "$GREEN" "Permissions for $LOG_FILE_PATH set to 664."
    else
      log_color "$RED" "Failed to set permissions (664) for $LOG_FILE_PATH after chown."
      log_color "$RED" "Current permissions of $LOG_FILE_PATH:"
      ls -ld "$LOG_FILE_PATH" >&2 || true
    fi
  else
    log_color "$RED" "Failed to set ownership for $LOG_FILE_PATH to $TARGET_USER:$target_group."
    log_color "$YELLOW" "Ensure user '$TARGET_USER' and group '$target_group' exist."
    log_color "$YELLOW" "Log file $LOG_FILE_PATH remains owned by root. Manual permission adjustment needed to run as '$TARGET_USER'."
  fi

  # Ensure config file is readable by the target user (it's created by root) and has standard permissions
  if [ -f "$CONFIG_FILE_PATH" ]; then
    log_color "$CYAN" "Ensuring config file $CONFIG_FILE_PATH is readable by $TARGET_USER (setting permissions to 644)..."
    if ! chmod 644 "$CONFIG_FILE_PATH"; then
      log_color "$RED" "Failed to set permissions for $CONFIG_FILE_PATH."
      log_color "$RED" "Current permissions of $CONFIG_FILE_PATH:"
      ls -ld "$CONFIG_FILE_PATH" >&2 || true
    fi
  fi # If config file doesn't exist, create_default_config will handle it later.
}

build_from_source() {
  local arch_go="$1"
  log_color "$BLUE" "Attempting to build DNS-collector from source."

  # Check for Go installation
  if ! install_go "$arch_go"; then
    log_color "$RED" "Go installation failed for architecture $arch_go. Cannot proceed with building from source. Exiting."
    exit 1 # Critical failure
  fi
  # install_go function handles checks and PATH updates if successful

  # Install git if not present
  install_package "git"

  log_color "$CYAN" "Cloning DNS-collector repository into $TMP_BUILD_DIR/DNS-collector..."

  # Save current PWD to return later if necessary, though trap should handle cleanup
  local ORIGINAL_PWD
  ORIGINAL_PWD=$(pwd)
  cd "$TMP_BUILD_DIR" || {
    log_color "$RED" "Failed to change directory to $TMP_BUILD_DIR. Aborting build."
    exit 1
  }

  if [ -d "DNS-collector" ]; then # Should not happen in a fresh mktemp dir, but good practice
    log_color "$YELLOW" "DNS-collector directory already exists in temp build dir. Removing it..."
    rm -rf "DNS-collector"
  fi

  if ! git clone --depth 1 https://github.com/dmachard/DNS-collector.git; then
    log_color "$RED" "Failed to clone DNS-collector repository. Check internet connection or Git installation."
    cd "$ORIGINAL_PWD" || true # Attempt to return
    exit 1                     # Critical failure
  fi

  cd "DNS-collector" || {
    log_color "$RED" "Failed to change directory to $TMP_BUILD_DIR/DNS-collector. Aborting build."
    exit 1
  }
  log_color "$CYAN" "Building DNS-collector in $(pwd)..."

  local build_output build_status
  # Capture stdout and stderr of the go build command
  if ! build_output=$(go build -o dnscollector . 2>&1); then
    build_status=$?
    log_color "$RED" "Build failed (exit status $build_status):"
    log_color "$RED" "Compiler output:\n$build_output"
    cd "$ORIGINAL_PWD" || true # Attempt to return
    exit 1                     # Critical failure
  fi

  if [ ! -f "dnscollector" ]; then
    log_color "$RED" "Build failed: dnscollector binary not found after 'go build'."
    cd "$ORIGINAL_PWD" || true # Attempt to return
    exit 1                     # Critical failure
  fi

  log_color "$CYAN" "Installing built dnscollector to $INSTALL_DIR..."
  mv dnscollector "$INSTALL_DIR/"
  chmod +x "$INSTALL_DIR/dnscollector"

  cd "$ORIGINAL_PWD" || true # Return to original directory
  log_color "$GREEN" "DNS-collector installed successfully from source!"
}

create_systemd_service() {
  local service_file_path="/etc/systemd/system/dns-collector.service"
  log_color "$BLUE" "Creating systemd service file for DNS-collector at $service_file_path..."

  local actual_target_group
  actual_target_group=$(id -gn "$TARGET_USER" 2>/dev/null)
  if [ -z "$actual_target_group" ]; then
    log_color "$YELLOW" "Warning: Could not determine primary group for user '$TARGET_USER' for systemd service. Using '$TARGET_USER' as fallback for Group= directive."
    actual_target_group="$TARGET_USER"
  fi

  if [ -f "$service_file_path" ]; then
    local date_timestamp
    date_timestamp=$(date +%Y%m%d%H%M%S)-$$."$RANDOM"
    local date_status=$?
    local backup_service_file_path # Declare

    if [ $date_status -ne 0 ] || [ -z "$date_timestamp" ]; then
      log_color "$YELLOW" "Warning: 'date' command failed to generate timestamp for backup of systemd service file. Using a generic '.bak' suffix."
      backup_service_file_path="${service_file_path}.bak"
    else
      backup_service_file_path="${service_file_path}.${date_timestamp}.bak"
    fi
    log_color "$YELLOW" "Existing systemd service file found at $service_file_path."
    log_color "$CYAN" "Backing up existing service file to $backup_service_file_path..."
    if ! cp "$service_file_path" "$backup_service_file_path"; then
      log_color "$RED" "Warning: Failed to create backup of $service_file_path. Proceeding with overwrite."
      log_color "$RED" "Current permissions of source file $service_file_path:"
      ls -ld "$service_file_path" >&2 || true
      log_color "$RED" "Current permissions of target directory $(dirname "$backup_service_file_path"):"
      ls -ld "$(dirname "$backup_service_file_path")" >&2 || true
    else
      log_color "$GREEN" "Backed up existing service file to $backup_service_file_path."
    fi
    log_color "$CYAN" "Overwriting $service_file_path with new configuration..."
  fi

  cat <<EOF >"$service_file_path"
[Unit]
Description=DNS Collector Service
Documentation=https://github.com/dmachard/DNS-collector
# Ensure dns-collector starts after the network is online and after the DNS server
# (e.g., unbound) that provides the DNSTap socket is ready.
After=network-online.target unbound.service
Wants=network-online.target unbound.service

[Service]
Type=simple

# Run dns-collector as the '$TARGET_USER' user and group.
User=$TARGET_USER
Group=$actual_target_group

# Command to start dns-collector
# The binary and config file are placed by this script.
ExecStart=$INSTALL_DIR/dnscollector -config $CONFIG_FILE_PATH

RuntimeDirectory=dns-collector
PIDFile=/run/dns-collector/dns-collector.pid

# Restart policy
Restart=on-failure
RestartSec=5s

# ----------------------------
# Security hardening
# ----------------------------
ProtectSystem=full
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
NoNewPrivileges=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
CapabilityBoundingSet=~CAP_SYS_ADMIN ~CAP_SYS_PTRACE ~CAP_SYS_BOOT ~CAP_SYS_MODULE ~CAP_SYS_RAWIO ~CAP_SYS_TIME ~CAP_SETUID ~CAP_SETGID ~CAP_SETPCAP ~CAP_SYS_CHROOT ~CAP_NET_ADMIN ~CAP_SYSLOG

# ----------------------------------------------------------------
# Filesystem access controls
# Expose exactly what /bin/sh (dash) and its libraries need, then
# keep everything else hidden. On ARM64 Debian:
#  • /bin/sh → /usr/bin/dash
#  • loader: /lib/ld-linux-aarch64.so.1
#  • libraries: /lib/aarch64-linux-gnu
# ----------------------------------------------------------------
ReadOnlyPaths=/usr/bin/dash
ReadOnlyPaths=/lib/ld-linux-aarch64.so.1
ReadOnlyPaths=/lib/aarch64-linux-gnu

# -------------------------------------------------------------
# The dns-collector binary and config (read-only), and the two
# writable paths: the log directory and /run/unbound
# dns-collector needs to write to its log file and read/write the DNSTap socket.
# RuntimeDirectory handles /run/dns-collector/
# Ensure the service can read its binary and config, and write to its log and socket.
# -------------------------------------------------------------
ReadOnlyPaths=$INSTALL_DIR/dnscollector
ReadOnlyPaths=$CONFIG_FILE_PATH

# Make /var/log/dns-collector/dns-collector.log writable
ReadWritePaths=$LOG_FILE_DIR
ReadWritePaths=$DNSTAP_SOCKET_DIR

# IMPORTANT for DNSTap Socket Access:
# The ReadWritePaths directive allows systemd to grant access, but the underlying
# filesystem permissions on $DNSTAP_SOCKET_PATH must also permit the '$TARGET_USER' user
# (or its group '$actual_target_group') to write to it.

StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

  log_color "$GREEN" "Systemd service file created at $service_file_path."
  log_color "$CYAN" "Reloading systemd daemon..."
  systemctl daemon-reload
  log_color "$CYAN" "Enabling dns-collector service to start on boot..."
  systemctl enable dns-collector.service
  log_color "$GREEN" "DNS-collector service enabled."
  log_color "$YELLOW" "--- Important DNSTap Socket Configuration ---"
  log_color "$YELLOW" "The dns-collector service will create the DNSTap socket at: $DNSTAP_SOCKET_PATH"
  log_color "$YELLOW" "1. Ensure Unbound is configured to output DNSTap to this socket path."
  log_color "$YELLOW" "2. The socket permissions MUST allow the '$TARGET_USER' user (running dns-collector) to write to it."
  log_color "$YELLOW" "3. You might need to adjust the unbound configuration (e.g., socket permissions/umask)."
  local required_socket_group="unbound" # Common group for Unbound's socket
  # Since TARGET_USER is "unbound", we expect it to be in the "unbound" group.
  if getent group "$required_socket_group" >/dev/null 2>&1; then
    if id -nG "$TARGET_USER" | grep -qw "$required_socket_group"; then
      log_color "$GREEN" "CONFIRMED: User '$TARGET_USER' is a member of the '$required_socket_group' group."
    else
      log_color "$RED" "CRITICAL WARNING: User '$TARGET_USER' (expected to be 'unbound') is NOT currently a member of the '$required_socket_group' group."
      log_color "$RED" "This is highly unexpected for the 'unbound' user. Please check system configuration and ensure the 'unbound' user is part of the 'unbound' group."
      log_color "$RED" "Manual intervention may be required: 'sudo usermod -aG $required_socket_group $TARGET_USER' (then reboot or relogin if necessary)."
    fi
  else
    log_color "$RED" "CRITICAL WARNING: The group '$required_socket_group' (expected to be 'unbound') was not found on this system."
    log_color "$RED" "This indicates 'unbound' might not be installed correctly or its group is missing. Please ensure the 'unbound' package and its user/group are set up."
  fi
}

perform_post_installation_checks() {
  log_color "$BLUE" "Performing post-installation check on DNSTap socket permissions..."
  if [ -S "$DNSTAP_SOCKET_PATH" ]; then
    local socket_perms
    local socket_owner
    local socket_group
    # Use stat to get detailed info robustly
    read -r socket_perms socket_owner socket_group < <(stat -c "%A %U %G" "$DNSTAP_SOCKET_PATH" 2>/dev/null)
    if [ -n "$socket_perms" ]; then
      log_color "$CYAN" "DNSTap socket '$DNSTAP_SOCKET_PATH' found with permissions: $socket_perms, Owner: $socket_owner, Group: $socket_group"
      # Check if the TARGET_USER (typically 'unbound') can write to the socket.
      # This could be because:
      # 1. TARGET_USER is the owner and owner has write permission.
      # 2. TARGET_USER is in the socket's group and group has write permission.
      # 3. Others have write permission (least secure).
      local unbound_can_write=false
      if [[ "$socket_owner" == "$TARGET_USER" && "${socket_perms:2:1}" == "w" ]]; then
        unbound_can_write=true
        log_color "$GREEN" "Reason: Socket is owned by '$TARGET_USER' and owner has write permission."
      elif id -nG "$TARGET_USER" 2>/dev/null | grep -qw "$socket_group" && [[ "${socket_perms:5:1}" == "w" ]]; then
        unbound_can_write=true
        log_color "$GREEN" "Reason: User '$TARGET_USER' is in group '$socket_group' and group has write permission."
      elif [[ "${socket_perms:8:1}" == "w" ]]; then
        unbound_can_write=true
        # This case is functional but less secure.
        log_color "$YELLOW" "Reason: Socket is world-writable. This allows '$TARGET_USER' to write, but is generally not recommended for security."
      fi

      if [ "$unbound_can_write" == true ]; then
        log_color "$GREEN" "Socket permissions appear suitable for the '$TARGET_USER' user to write."
      else
        # Existing warning message, but ensure it refers to TARGET_USER and provides clearer context
        log_color "$YELLOW" "Warning: Socket permissions ($socket_perms, Owner: $socket_owner, Group: $socket_group) may NOT allow the '$TARGET_USER' user to write."
        log_color "$YELLOW" "The '$TARGET_USER' user (running the DNS server, e.g., Unbound) needs write access to '$DNSTAP_SOCKET_PATH' (created by dns-collector, also running as '$TARGET_USER')."
        log_color "$YELLOW" "This typically means the socket owner ('$socket_owner') should be '$TARGET_USER' with write permission, or '$TARGET_USER' should be in group '$socket_group' with group write permission."
        log_color "$YELLOW" "If dns-collector (as '$TARGET_USER') created this socket, owner permissions should grant access. If not, check umask or how dns-collector sets socket permissions (e.g., ideally to 0660 for group '$TARGET_USER')."
      fi
    else
      log_color "$YELLOW" "Warning: Could not retrieve permissions for socket '$DNSTAP_SOCKET_PATH' using stat."
    fi
  else
    log_color "$YELLOW" "Warning: DNSTap socket '$DNSTAP_SOCKET_PATH' was not found after attempting to start dns-collector."
    log_color "$YELLOW" "Check the dns-collector service status ('journalctl -u dns-collector.service') and configuration file ('$CONFIG_FILE_PATH')."
  fi
}

validate_dns_collector_config() {
  log_color "$BLUE" "Validating DNS-collector configuration file: $CONFIG_FILE_PATH..."
  local output
  local exit_code

  # Ensure the binary exists and is executable before trying to validate
  if [ ! -x "$INSTALL_DIR/dnscollector" ]; then
    log_color "$RED" "DNS-collector binary not found or not executable at $INSTALL_DIR/dnscollector."
    log_color "$RED" "Cannot validate configuration. Please check the installation."
    exit 1
  fi

  # Ensure the PID file directory exists and is writable by TARGET_USER for the validation step.
  # This mimics what systemd's RuntimeDirectory would do for the actual service.
  # The pid-file path is taken from the default config.
  local pid_file_path_in_config="/run/dns-collector/dns-collector.pid" # As defined in create_default_config
  local pid_dir
  pid_dir=$(dirname "$pid_file_path_in_config")

  log_color "$CYAN" "Ensuring PID directory '$pid_dir' exists and is writable by '$TARGET_USER' for validation..."
  if ! mkdir -p "$pid_dir"; then
    log_color "$RED" "Failed to create PID directory '$pid_dir'. Validation cannot proceed reliably."
    exit 1
  fi
  # TARGET_USER is 'unbound', its primary group is typically 'unbound'.
  if ! chown "$TARGET_USER:$TARGET_USER" "$pid_dir"; then # Systemd RuntimeDirectory would do this based on User=
    log_color "$RED" "Warning: Failed to set ownership of PID directory '$pid_dir' to '$TARGET_USER'. Validation may still fail if not writable."
  fi
  if ! chmod 0755 "$pid_dir"; then # Standard permissions for such a directory
    log_color "$RED" "Warning: Failed to set permissions of PID directory '$pid_dir'. Validation may still fail if not writable."
  fi

  # Verify the directory is now writable by the target user
  if ! sudo -u "$TARGET_USER" test -w "$pid_dir"; then
    log_color "$RED" "Error: PID directory '$pid_dir' is not writable by user '$TARGET_USER' after setup."
    log_color "$RED" "Cannot validate configuration. Please check directory permissions and user/group setup."
    ls -ld "$pid_dir" >&2 || true # Show current permissions
    exit 1
  fi
  log_color "$GREEN" "PID directory '$pid_dir' is writable by '$TARGET_USER'."

  # Use timeout to prevent indefinite hanging. 15 seconds should be ample for a config test.
  set +e # Temporarily disable exit on error for the next command
  output=$(timeout 15s "$INSTALL_DIR/dnscollector" -config "$CONFIG_FILE_PATH" -test-config 2>&1)
  exit_code=$?
  set -e                          # Re-enable exit on error
  if [ $exit_code -eq 124 ]; then # Exit code 124 means timeout occurred
    log_color "$RED" "DNS-collector configuration validation TIMED OUT after 15 seconds."
    log_color "$RED" "This may indicate an issue with the dns-collector binary or a problematic configuration that causes it to hang."
    log_color "$RED" "Output (if any before timeout):\n$output"
    log_color "$RED" "Please try running the validation manually: sudo $INSTALL_DIR/dnscollector -config $CONFIG_FILE_PATH -test-config"
    exit 1
  elif [ $exit_code -eq 0 ] && (echo "$output" | grep -q "config OK" || echo "$output" | grep -q "main - write pid="); then
    log_color "$GREEN" "DNS-collector configuration is valid."
    log_color "$CYAN" "Validation output:\n$output" # Show full output for confirmation
  else
    log_color "$RED" "DNS-collector configuration validation FAILED."
    log_color "$RED" "Command exit code: $exit_code"
    [[ $exit_code -eq 127 ]] && log_color "$RED" "(Exit code 127 typically means 'command not found' - check binary path and permissions)"
    log_color "$RED" "Output:\n$output"
    log_color "$RED" "Please check the configuration file '$CONFIG_FILE_PATH' or the dns-collector binary. Aborting installation/update."
    exit 1 # Critical error, stop the script
  fi
}

restart_services() {
  log_color "$CYAN" "Attempting to restart services..."
  # Restart dns-collector service
  log_color "$CYAN" "Restarting dns-collector.service..."
  if systemctl restart dns-collector.service; then
    log_color "$GREEN" "dns-collector.service restarted successfully."
  else
    log_color "$RED" "Error: Failed to restart dns-collector.service. Please check manually: 'sudo systemctl restart dns-collector.service'. Review logs: 'journalctl -u dns-collector.service'."
  fi
  sleep 3 # Give dns-collector a moment to initialize
  # Restart unbound service if it's active or enabled
  log_color "$CYAN" "Checking and restarting unbound.service..."
  if systemctl is-active --quiet unbound.service || systemctl is-enabled --quiet unbound.service; then
    if systemctl restart unbound.service; then
      log_color "$GREEN" "unbound.service restarted successfully."
    else
      log_color "$YELLOW" "Warning: Failed to restart unbound.service. Please check manually: 'sudo systemctl restart unbound.service'. Review logs: 'journalctl -u unbound.service'."
    fi
  else
    log_color "$YELLOW" "Warning: unbound.service is not active or not enabled. Skipping unbound restart."
  fi
}

pre_installation_service_check_and_stop() {
  log_color "$BLUE" "--- Pre-installation Service Checks ---"
  local services_to_check=("dns-collector.service" "unbound.service")
  local service_stopped=false
  for service_name in "${services_to_check[@]}"; do
    log_color "$CYAN" "Checking status of $service_name..."
    if systemctl is-active --quiet "$service_name"; then
      log_color "$YELLOW" "$service_name is currently active. Attempting to stop it..."
      if systemctl stop "$service_name"; then
        log_color "$GREEN" "$service_name stopped successfully."
        service_stopped=true
      else
        log_color "$RED" "Failed to stop $service_name. Please check manually."
        # Optionally, you might want to exit here if stopping is critical
        # exit 1
      fi
    else
      log_color "$GREEN" "$service_name is not active or does not exist."
    fi
  done
  if [ "$service_stopped" = true ]; then
    log_color "$CYAN" "Giving services a moment to fully stop..."
    sleep 3 # Brief pause
  fi
  log_color "$BLUE" "--- End Pre-installation Service Checks ---"
}

# --- Main Script ---
#
# High-Level Installation Steps:
# 1.  Check for root privileges and re-execute with `sudo` if needed.
# 2.  Create temporary directories.
# 3.  Stop `dns-collector` and `unbound` services if they are running.
# 4.  Check permissions for critical paths (installation, configuration, log).
# 5.  Ensure Unbound's `/run/unbound` directory is correctly configured via tmpfiles.d.
# 6.  Determine system architecture.
# 7.  Attempt to download and install a pre-built binary.
# 8.  If pre-built binary installation fails or is not applicable, confirm and build from source (may install Go/Git).
# 9.  Create/update the default `dns-collector` configuration file (backs up existing).
# 10. Validate the `dns-collector` configuration.
# 11. Set up log directory and file permissions for the `unbound` user.
# 12. Create and enable the `dns-collector` systemd service.
# 13. Restart `dns-collector` and `unbound` services.
# 14. Perform post-installation checks, including DNSTap socket permissions.

# Check if running as root, if not, re-execute with sudo
if [ "$EUID" -ne 0 ]; then
  log_color "$YELLOW" "This script needs to be run as root to install packages and place files in system directories."
  log_color "$CYAN" "Attempting to re-launch with sudo..."
  # -E preserves the environment, which can be important for things like HOME
  exec sudo -E "$0" "$@"
fi

log_color "$BLUE" "Starting DNS-collector installation..."

# Create temporary directories
TMP_DOWNLOAD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/dnscollector_dl.XXXXXX")
TMP_EXTRACT_DIR=$(mktemp -d "${TMPDIR:-/tmp}/dnscollector_ext.XXXXXX")
TMP_BUILD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/dnscollector_build.XXXXXX")

# --- Pre-installation service checks and stops ---
pre_installation_service_check_and_stop

# --- Path Permissions Checks ---
log_color "$BLUE" "Checking configured path permissions..."

# Ensure INSTALL_DIR exists, creating it if necessary
if [[ ! -d "$INSTALL_DIR" ]]; then
  log_color "$CYAN" "Installation directory $INSTALL_DIR does not exist. Creating it..."
  # Use install -d -m to create the directory with standard 0755 permissions
  if ! install -d -m 0755 "$INSTALL_DIR"; then
    log_color "$RED" "Failed to create installation directory $INSTALL_DIR. Exiting."
    exit 1
  fi
  log_color "$GREEN" "Installation directory $INSTALL_DIR created successfully."
fi

check_path_permissions "$INSTALL_DIR" "Installation Directory" true # INSTALL_DIR is a directory itself
check_path_permissions "$CONFIG_FILE_PATH" "Configuration File Path"
check_path_permissions "$LOG_FILE_PATH" "Log File Path"

# Apply tmpfiles configuration for unbound socket directory.
# This first call might not create the directory if the config file is missing,
# but check_unbound_tmpfiles will create the file and call systemd-tmpfiles again if needed.
if [ -f "/etc/tmpfiles.d/unbound.conf" ]; then
  log_color "$CYAN" "Applying existing unbound tmpfiles configuration for /run/unbound..."
  systemd-tmpfiles --create /etc/tmpfiles.d/unbound.conf || log_color "$YELLOW" "Warning: Failed to apply existing unbound tmpfiles configuration. Will attempt to create/fix it next..." >&2
else
  log_color "$CYAN" "Unbound tmpfiles configuration /etc/tmpfiles.d/unbound.conf not found. It will be handled by the next call to check_unbound_tmpfiles."
fi
check_unbound_tmpfiles

# Now that /run/unbound exists (mode 0755, unbound:unbound), verify DNSTAP_SOCKET_PATH
check_path_permissions "$DNSTAP_SOCKET_PATH" "DNSTap Socket Path"
log_color "$GREEN" "All configured paths/directories are accessible and writable."

# Get system architecture for binary download
ARCH=$(check_arch)

if [ "$ARCH" == "unsupported" ]; then
  log_color "$RED" "Unsupported architecture: $(uname -m). Cannot proceed with installation or building from source."
  exit 1
fi

# Attempt to download pre-built binary
log_color "$CYAN" "Attempting to find pre-built binary for $ARCH..."
RELEASE_URL="" # Initialize to empty

install_package "curl"
install_package "jq"
install_package "coreutils" "timeout" # Ensure 'timeout' command is available

# Attempt to fetch release URL if curl and jq are available
# The install_package function ensures they are available or exits.
# So, we can assume they are present here if the script hasn't exited.
API_URL="https://api.github.com/repos/dmachard/DNS-collector/releases/latest"

# Fetch the JSON response and HTTP status code
# Create a temporary file to store the body, and get HTTP code separately.
# This is more robust than trying to parse a combined string if the body has unexpected newlines.
TEMP_JSON_BODY=$(mktemp "${TMPDIR:-/tmp}/dnscollector_api.XXXXXX")

# -sS: Show errors, but silent on success.
# -w '%{http_code}': Write HTTP code to stdout.
# -o "$TEMP_JSON_BODY": Write response body to the temporary file.
HTTP_CODE=$(curl --connect-timeout 15 --retry 3 -sS -w "%{http_code}" -o "$TEMP_JSON_BODY" "$API_URL")

if [ "$HTTP_CODE" = "200" ]; then
  # Suppress jq errors with 2>/dev/null; tr -d to remove potential CR/LF; head -n 1 for safety.
  TAG_NAME=$(jq -r '.tag_name' "$TEMP_JSON_BODY" 2>/dev/null | tr -d '\r\n')

  if [ -n "$TAG_NAME" ] && [ "$TAG_NAME" != "null" ]; then
    # Validate the format of TAG_NAME (e.g., starts with 'v' followed by digits and dots, or just digits and dots)
    if [[ "$TAG_NAME" =~ ^v[0-9]+(\.[0-9]+)*$ ]]; then
      # Remove leading 'v' if present from tag_name to get the version string
      VERSION="${TAG_NAME#v}"
      # Construct the expected asset name based on the new convention
      EXPECTED_ASSET_NAME="DNS-collector_${VERSION}_linux_${ARCH}.tar.gz"
      log_color "$CYAN" "Fetching latest release information from GitHub API. Looking for asset: $EXPECTED_ASSET_NAME"

      # Use jq to find this specific asset by its constructed name
      TEMP_URL=$(jq -r ".assets[] | select(.name == \"$EXPECTED_ASSET_NAME\") | .browser_download_url" "$TEMP_JSON_BODY" 2>/dev/null | tr -d '\r\n' | head -n 1)

      if [ -n "$TEMP_URL" ] && [ "$TEMP_URL" != "null" ]; then
        RELEASE_URL="$TEMP_URL"
        log_color "$GREEN" "Found pre-built binary URL: $RELEASE_URL"
      else
        log_color "$YELLOW" "Could not find asset '$EXPECTED_ASSET_NAME' in the latest GitHub release, or assets array was missing/empty."
      fi
    else
      log_color "$YELLOW" "Extracted tag_name '$TAG_NAME' does not appear to be a valid version tag format (e.g., vX.Y.Z). Skipping pre-built binary for this tag."
      # RELEASE_URL remains empty, leading to fallback logic
    fi
  else
    log_color "$YELLOW" "Could not extract tag_name from the latest GitHub release JSON."
  fi
else
  log_color "$RED" "Failed to fetch release data from GitHub API. HTTP Status: $HTTP_CODE"
  log_color "$RED" "Response body (from $TEMP_JSON_BODY):$(cat "$TEMP_JSON_BODY")"
  # Delete the temporary JSON body if the HTTP request was not successful to avoid confusion
  if [ -f "$TEMP_JSON_BODY" ]; then
    rm -f "$TEMP_JSON_BODY"
  fi
fi

binary_install_successful=false # Flag to track success of pre-built binary installation

if [ -n "$RELEASE_URL" ]; then
  FILENAME=$(basename "$RELEASE_URL")
  DOWNLOAD_PATH="$TMP_DOWNLOAD_DIR/$FILENAME"

  install_package "wget"

  log_color "$CYAN" "Downloading $FILENAME to $DOWNLOAD_PATH..."
  if ! wget -L --quiet --tries=3 --timeout=15 "$RELEASE_URL" -O "$DOWNLOAD_PATH"; then
    log_color "$RED" "Failed to download pre-built binary from $RELEASE_URL."
    # wget failed, $DOWNLOAD_PATH might be missing or empty.
    # The -s check below will handle this.
  fi

  # Check if file exists and is non-empty before attempting extraction
  if [ -s "$DOWNLOAD_PATH" ]; then
    log_color "$CYAN" "Extracting $FILENAME to $TMP_EXTRACT_DIR..."
    # DNS-collector tarballs have the binary at the root
    if tar -xzf "$DOWNLOAD_PATH" -C "$TMP_EXTRACT_DIR"; then # Check tar success
      if [ -f "$TMP_EXTRACT_DIR/dnscollector" ]; then
        log_color "$CYAN" "Installing dnscollector to $INSTALL_DIR..."
        mv "$TMP_EXTRACT_DIR/dnscollector" "$INSTALL_DIR/"
        chmod +x "$INSTALL_DIR/dnscollector"
        # create_log_directory_if_needed is called by setup_log_and_permissions
        log_color "$GREEN" "DNS-collector installed successfully from pre-built binary!"
        binary_install_successful=true # Set flag on full success
      else
        log_color "$RED" "Failed to find 'dnscollector' in the extracted archive from $DOWNLOAD_PATH."
        # Fallback will be triggered
      fi
    else # tar failed
      log_color "$RED" "Failed to extract archive $DOWNLOAD_PATH. It might be corrupted."
    fi
  else
    # This message is shown if $DOWNLOAD_PATH is missing or empty.
    # If wget failed, its specific error message was already printed.
    # This clarifies that the downloaded content is not usable.
    log_color "$RED" "Downloaded archive $DOWNLOAD_PATH is not usable (missing or empty); skipping extraction."
  fi
fi

# --- Fallback to Building from Source ---
# Check the flag to decide on fallback or exit
if [ "$binary_install_successful" = true ]; then
  log_color "$GREEN" "Pre-built binary installation was successful. Skipping fallback to source build."
  # The script will now proceed to common post-installation steps below.
else
  # Pre-built binary installation failed or was not attempted.
  # Determine the reason for fallback for a more specific message
  if [ -z "$RELEASE_URL" ]; then # True if RELEASE_URL was never set (no suitable binary found initially or API failed)
    log_color "$YELLOW" "No suitable pre-built binary found for $ARCH (or API fetch failed). Falling back to building from source."
  else # True if RELEASE_URL was set, but the pre-built binary installation process failed at some point
    log_color "$YELLOW" "Pre-built binary installation process failed for $ARCH. Falling back to building from source."
  fi
  confirm_fallback
  build_from_source "$ARCH" # Call the function
fi

# --- Common Post-Installation Steps (executed if either method succeeded) ---
# Proceed with configuration and service setup
create_default_config
validate_dns_collector_config
setup_log_and_permissions # Call before create_systemd_service as it might use TARGET_USER's group
create_systemd_service
restart_services # Call the helper function
perform_post_installation_checks
