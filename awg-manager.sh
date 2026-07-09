#!/bin/bash

# AmneziaWG server installer
# https://github.com/potap1978/amneziawg-install-SRC.sh
# Updated with AmneziaWG 2.0 support

RED='\033[0;31m'
ORANGE='\033[0;33m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
NC='\033[0m'
info()  { echo -e "${CYAN}[INFO]${NC} $1"; }
ok()    { echo -e "${GREEN}[OK]${NC} $1"; }
warn()  { echo -e "${ORANGE}[WARN]${NC} $1"; }
err()   { echo -e "${RED}[ERR]${NC} $1"; }

AMNEZIAWG_DIR="/etc/amnezia/amneziawg"

# Safely quote a value for inclusion in a sourced params file
# Escapes single quotes and wraps in single quotes to prevent shell injection
function safeQuoteParam() {
    local VALUE="$1"
    # Replace single quotes with '\'' (end quote, escaped quote, start quote)
    local ESCAPED="${VALUE//\'/\'\\\'\'}"
    echo "'${ESCAPED}'"
}

function isRoot() {
    if [ "${EUID}" -ne 0 ]; then
    echo "You need to run this script as root"
    exit 1
    fi
}

function checkVirt() {
    if [ "$(systemd-detect-virt)" == "openvz" ]; then
    echo "OpenVZ is not supported"
    exit 1
    fi

    if [ "$(systemd-detect-virt)" == "lxc" ]; then
    echo "LXC is not supported (yet)."
    echo "WireGuard can technically run in an LXC container,"
    echo "but the kernel module has to be installed on the host,"
    echo "the container has to be run with some specific parameters"
    echo "and only the tools need to be installed in the container."
    exit 1
    fi
}

function checkOS() {
    source /etc/os-release
    OS="${ID}"
    if [[ ${OS} == "debian" || ${OS} == "raspbian" ]]; then
    if [[ ${VERSION_ID} -lt 11 ]]; then
        echo "Your version of Debian (${VERSION_ID}) is not supported. Please use Debian 11 Bullseye or later"
        exit 1
    fi
    OS=debian # overwrite if raspbian
    elif [[ ${OS} == "ubuntu" ]]; then
    RELEASE_YEAR=$(echo "${VERSION_ID}" | cut -d'.' -f1)
    if [[ ${RELEASE_YEAR} -lt 20 ]]; then
        echo "Your version of Ubuntu (${VERSION_ID}) is not supported. Please use Ubuntu 20.04 or later"
        exit 1
    fi
    elif [[ ${OS} == "fedora" ]]; then
    if [[ ${VERSION_ID} -lt 39 ]]; then
        echo "Your version of Fedora (${VERSION_ID}) is not supported. Please use Fedora 39 or later"
        exit 1
    fi
    elif [[ ${OS} == 'centos' ]] || [[ ${OS} == 'almalinux' ]] || [[ ${OS} == 'rocky' ]]; then
    if [[ ${VERSION_ID} == 7* ]] || [[ ${VERSION_ID} == 8* ]]; then
        echo "Your version of CentOS (${VERSION_ID}) is not supported. Please use CentOS 9 or later"
        exit 1
    fi
    else
    echo "Looks like you aren't running this installer on a Debian, Ubuntu, Fedora, CentOS, AlmaLinux or Rocky Linux system"
    exit 1
    fi
}

function getHomeDirForClient() {
    local CLIENT_NAME=$1

    if [ -z "${CLIENT_NAME}" ]; then
    echo "Error: getHomeDirForClient() requires a client name as argument"
    exit 1
    fi

    # Home directory of the user, where the client configuration will be written
    if [ -e "/home/${CLIENT_NAME}" ]; then
    # if $1 is a user name
    HOME_DIR="/home/${CLIENT_NAME}"
    elif [ "${SUDO_USER}" ]; then
    # if not, use SUDO_USER
    if [ "${SUDO_USER}" == "root" ]; then
        # If running sudo as root
        HOME_DIR="/root"
    else
        HOME_DIR="/home/${SUDO_USER}"
    fi
    else
    # if not SUDO_USER, use /root
    HOME_DIR="/root"
    fi

    echo "$HOME_DIR"
}

function initialCheck() {
    isRoot
    checkVirt
    checkOS
}

# Parse a range string "min-max" or single value into MIN and MAX variables
# Uses indirect variable assignment via printf -v to set caller's variables by name
#
# NOTE: This function only validates format and that min <= max. It does NOT
# validate bounds - callers must use validateRange() to check domain-specific
# bounds (e.g., [5-2147483647] for H parameters, [15-150] for S parameters).
function parseRange() {
    local INPUT="$1"  # SECURITY: Must quote to prevent shell injection
    local MIN_VAR_NAME="$2"  # Name of variable to store min value (indirect assignment)
    local MAX_VAR_NAME="$3"  # Name of variable to store max value (indirect assignment)
    
    # Validate input is not empty
    if [[ -z "${INPUT}" ]]; then
    return 1
    fi
    
    if [[ ${INPUT} =~ ^([0-9]+)-([0-9]+)$ ]]; then
    # Force base-10 interpretation to avoid octal issues with leading zeros
    # e.g., "010" would be interpreted as 8 (octal) without 10# prefix
    local MIN=$((10#${BASH_REMATCH[1]}))
    local MAX=$((10#${BASH_REMATCH[2]}))
    
    # Validate that min <= max
    if (( MIN > MAX )); then
        return 1
    fi
    
    # Indirect assignment: sets the variable named by $MIN_VAR_NAME to $MIN
    printf -v "$MIN_VAR_NAME" '%s' "${MIN}"
    printf -v "$MAX_VAR_NAME" '%s' "${MAX}"
    elif [[ ${INPUT} =~ ^[0-9]+$ ]]; then
    # Single value: use as both min and max
    # Force base-10 interpretation here as well
    local VAL=$((10#${INPUT}))
    printf -v "$MIN_VAR_NAME" '%s' "${VAL}"
    printf -v "$MAX_VAR_NAME" '%s' "${VAL}"
    else
    return 1
    fi
    return 0
}

# Check if two ranges overlap
# Returns 0 (true) if ranges overlap, 1 (false) if they don't
#
# Note: This uses STRICT non-overlap detection where ranges must be fully separated.
# Ranges that share a boundary point (e.g., [5-100] and [100-200]) ARE considered
# overlapping because the value 100 could be selected from either range.
# For AmneziaWG header randomization, this ensures each H parameter produces
# values from completely distinct ranges, maximizing entropy and preventing
# any single value from appearing in multiple parameters.
#
# To create non-overlapping ranges, ensure: range1_max < range2_min
# Example: [5-99] and [100-200] do NOT overlap (99 < 100)
function rangesOverlap() {
    local MIN1=$1
    local MAX1=$2
    local MIN2=$3
    local MAX2=$4
    
    # Ranges do NOT overlap if: max1 < min2 OR max2 < min1 (strict inequality)
    # This means [5-100] and [100-200] DO overlap (100 is not < 100)
    if (( MAX1 < MIN2 )) || (( MAX2 < MIN1 )); then
    return 1  # No overlap
    fi
    return 0  # Overlap exists
}

# Validate that a range is valid (min <= max) and within bounds
function validateRange() {
    local MIN=$1
    local MAX=$2
    local LOWER_BOUND=$3
    local UPPER_BOUND=$4
    
    if (( MIN > MAX )); then
    return 1
    fi
    if (( MIN < LOWER_BOUND )) || (( MAX > UPPER_BOUND )); then
    return 1
    fi
    return 0
}

# Generate non-overlapping random ranges for H1-H4
function generateH1AndH2AndH3AndH4Ranges() {
    # Size of each H1-H4 range (1e8). Chosen to provide a large randomization space
    # while staying well below the 32-bit signed int max (2,147,483,647) so that
    # four ranges plus minimum 1-unit gaps between them all fit within [MIN_VAL, MAX_VAL]
    local RANGE_SIZE=100000000
    local MIN_VAL=5
    local MAX_VAL=2147483647
    local GAP=1  # Minimum gap between segments to prevent boundary overlap
    
    # Calculate available range, rounding down to a multiple of 4 to ensure even distribution among 4 segments
    local RAW_AVAILABLE=$((MAX_VAL - MIN_VAL - GAP * 3))
    local AVAILABLE_RANGE=$((RAW_AVAILABLE - RAW_AVAILABLE % 4))
    
    # Generate 4 non-overlapping ranges by dividing the available space into 4 segments
    local SEGMENT_SIZE=$((AVAILABLE_RANGE / 4))
    
    # Validate that segment size is larger than range size
    if (( SEGMENT_SIZE <= RANGE_SIZE )); then
    # Fallback to deterministic fixed non-overlapping ranges when the calculated segment
    # size is too small to randomize positions for all four ranges. This ensures each
    # range has size RANGE_SIZE and is separated by at least GAP units.
    #
    # Note: With current constants (RANGE_SIZE=100M, MAX_VAL=2.1B), four ranges plus gaps
    # total ~400M which fits comfortably. This fallback exists for future-proofing if
    # constants are changed to values that reduce available randomization space.
    #
    # IMPORTANT: Constants must satisfy: MIN_VAL + 4*RANGE_SIZE + 3*GAP <= MAX_VAL
    # With current values: 5 + 4*100000000 + 3*1 = 400,000,008 <= 2,147,483,647 (OK)
    RANDOM_AWG_H1_MIN=${MIN_VAL}
    RANDOM_AWG_H1_MAX=$((MIN_VAL + RANGE_SIZE))
    RANDOM_AWG_H2_MIN=$((RANDOM_AWG_H1_MAX + GAP))
    RANDOM_AWG_H2_MAX=$((RANDOM_AWG_H2_MIN + RANGE_SIZE))
    RANDOM_AWG_H3_MIN=$((RANDOM_AWG_H2_MAX + GAP))
    RANDOM_AWG_H3_MAX=$((RANDOM_AWG_H3_MIN + RANGE_SIZE))
    RANDOM_AWG_H4_MIN=$((RANDOM_AWG_H3_MAX + GAP))
    RANDOM_AWG_H4_MAX=$((RANDOM_AWG_H4_MIN + RANGE_SIZE))
    return
    fi
    
    local RANDOM_OFFSET_MAX=$((SEGMENT_SIZE - RANGE_SIZE))
    
    # H1 range (segment 0)
    local H1_START=$((MIN_VAL + $(shuf -i0-${RANDOM_OFFSET_MAX} -n1)))
    RANDOM_AWG_H1_MIN=${H1_START}
    RANDOM_AWG_H1_MAX=$((H1_START + RANGE_SIZE))
    
    # H2 range (segment 1, with gap after H1's segment)
    local H2_START=$((MIN_VAL + SEGMENT_SIZE + GAP + $(shuf -i0-${RANDOM_OFFSET_MAX} -n1)))
    RANDOM_AWG_H2_MIN=${H2_START}
    RANDOM_AWG_H2_MAX=$((H2_START + RANGE_SIZE))
    
    # H3 range (segment 2, with gap after H2's segment)
    local H3_START=$((MIN_VAL + (SEGMENT_SIZE + GAP) * 2 + $(shuf -i0-${RANDOM_OFFSET_MAX} -n1)))
    RANDOM_AWG_H3_MIN=${H3_START}
    RANDOM_AWG_H3_MAX=$((H3_START + RANGE_SIZE))
    
    # H4 range (segment 3, with gap after H3's segment)
    local H4_SEGMENT_START=$((MIN_VAL + (SEGMENT_SIZE + GAP) * 3))
    
    # Adjust H4 segment start if necessary so that a full RANGE_SIZE fits before MAX_VAL
    # This prevents the edge case where randomization could produce a truncated range
    local H4_SEGMENT_MAX_START=$((MAX_VAL - RANGE_SIZE))
    if (( H4_SEGMENT_START > H4_SEGMENT_MAX_START )); then
    H4_SEGMENT_START=${H4_SEGMENT_MAX_START}
    fi
    
    # Recalculate RANDOM_OFFSET_MAX for H4 based on potentially adjusted segment
    local H4_RANDOM_OFFSET_MAX=$((MAX_VAL - H4_SEGMENT_START - RANGE_SIZE))
    if (( H4_RANDOM_OFFSET_MAX < 0 )); then
    H4_RANDOM_OFFSET_MAX=0
    fi
    
    local H4_START=$((H4_SEGMENT_START + $(shuf -i0-${H4_RANDOM_OFFSET_MAX} -n1)))
    
    # H4 range is guaranteed to fit within bounds due to pre-adjusted segment start
    local H4_END=$((H4_START + RANGE_SIZE))
    
    RANDOM_AWG_H4_MIN=${H4_START}
    RANDOM_AWG_H4_MAX=${H4_END}
    
    # Final validation: ensure all four ranges are non-overlapping
    # The segment-based generation above should prevent overlaps, but this serves
    # as a safety net for any edge cases (e.g., arithmetic boundary conditions)
    local HAS_OVERLAP=0
    if rangesOverlap "${RANDOM_AWG_H1_MIN}" "${RANDOM_AWG_H1_MAX}" "${RANDOM_AWG_H2_MIN}" "${RANDOM_AWG_H2_MAX}"; then
    HAS_OVERLAP=1
    fi
    if rangesOverlap "${RANDOM_AWG_H1_MIN}" "${RANDOM_AWG_H1_MAX}" "${RANDOM_AWG_H3_MIN}" "${RANDOM_AWG_H3_MAX}"; then
    HAS_OVERLAP=1
    fi
    if rangesOverlap "${RANDOM_AWG_H1_MIN}" "${RANDOM_AWG_H1_MAX}" "${RANDOM_AWG_H4_MIN}" "${RANDOM_AWG_H4_MAX}"; then
    HAS_OVERLAP=1
    fi
    if rangesOverlap "${RANDOM_AWG_H2_MIN}" "${RANDOM_AWG_H2_MAX}" "${RANDOM_AWG_H3_MIN}" "${RANDOM_AWG_H3_MAX}"; then
    HAS_OVERLAP=1
    fi
    if rangesOverlap "${RANDOM_AWG_H2_MIN}" "${RANDOM_AWG_H2_MAX}" "${RANDOM_AWG_H4_MIN}" "${RANDOM_AWG_H4_MAX}"; then
    HAS_OVERLAP=1
    fi
    if rangesOverlap "${RANDOM_AWG_H3_MIN}" "${RANDOM_AWG_H3_MAX}" "${RANDOM_AWG_H4_MIN}" "${RANDOM_AWG_H4_MAX}"; then
    HAS_OVERLAP=1
    fi
    
    # If overlaps remain, fall back to deterministic non-overlapping layout
    if (( HAS_OVERLAP )); then
    RANDOM_AWG_H1_MIN=${MIN_VAL}
    RANDOM_AWG_H1_MAX=$((RANDOM_AWG_H1_MIN + RANGE_SIZE))
    RANDOM_AWG_H2_MIN=$((RANDOM_AWG_H1_MAX + GAP))
    RANDOM_AWG_H2_MAX=$((RANDOM_AWG_H2_MIN + RANGE_SIZE))
    RANDOM_AWG_H3_MIN=$((RANDOM_AWG_H2_MAX + GAP))
    RANDOM_AWG_H3_MAX=$((RANDOM_AWG_H3_MIN + RANGE_SIZE))
    RANDOM_AWG_H4_MIN=$((RANDOM_AWG_H3_MAX + GAP))
    RANDOM_AWG_H4_MAX=$((RANDOM_AWG_H4_MIN + RANGE_SIZE))
    fi
}

# Read an H parameter range from user input with validation
# Uses indirect variable assignment to set SERVER_AWG_${H_NAME}_MIN and _MAX
function readHRange() {
    local H_NAME=$1
    local DEFAULT_MIN=$2
    local DEFAULT_MAX=$3
    # Variable names for indirect assignment via printf -v
    local RESULT_VAR_MIN="SERVER_AWG_${H_NAME}_MIN"
    local RESULT_VAR_MAX="SERVER_AWG_${H_NAME}_MAX"
    
    local INPUT=""
    local VALID=0
    
    until [[ ${VALID} == 1 ]]; do
    read -rp "Server AmneziaWG ${H_NAME} [5-2147483647] (format: min-max or single value): " -e -i "${DEFAULT_MIN}-${DEFAULT_MAX}" INPUT
    
    if parseRange "${INPUT}" "TEMP_MIN" "TEMP_MAX"; then
        if validateRange "${TEMP_MIN}" "${TEMP_MAX}" 5 2147483647; then
    # Indirect assignment: sets global variables by name
    printf -v "$RESULT_VAR_MIN" '%s' "${TEMP_MIN}"
    printf -v "$RESULT_VAR_MAX" '%s' "${TEMP_MAX}"
    VALID=1
        else
    echo -e "${ORANGE}Invalid range. Min must be <= Max and both must be between 5 and 2147483647.${NC}"
        fi
    else
        echo -e "${ORANGE}Invalid format. Use 'min-max' for a range or a single number.${NC}"
    fi
    done
}

function readH1AndH2AndH3AndH4Ranges() {
    # Validate that generateH1AndH2AndH3AndH4Ranges was called first
    # These variables must be set before using them as defaults
    if [[ -z "${RANDOM_AWG_H1_MIN}" ]] || [[ -z "${RANDOM_AWG_H1_MAX}" ]] || \
       [[ -z "${RANDOM_AWG_H2_MIN}" ]] || [[ -z "${RANDOM_AWG_H2_MAX}" ]] || \
       [[ -z "${RANDOM_AWG_H3_MIN}" ]] || [[ -z "${RANDOM_AWG_H3_MAX}" ]] || \
       [[ -z "${RANDOM_AWG_H4_MIN}" ]] || [[ -z "${RANDOM_AWG_H4_MAX}" ]]; then
    echo -e "${RED}ERROR: H1-H4 random ranges not initialized. Call generateH1AndH2AndH3AndH4Ranges first.${NC}"
    exit 1
    fi
    
    local H_NAMES=("H1" "H2" "H3" "H4")
    local RANDOM_MINS=("${RANDOM_AWG_H1_MIN}" "${RANDOM_AWG_H2_MIN}" "${RANDOM_AWG_H3_MIN}" "${RANDOM_AWG_H4_MIN}")
    local RANDOM_MAXS=("${RANDOM_AWG_H1_MAX}" "${RANDOM_AWG_H2_MAX}" "${RANDOM_AWG_H3_MAX}" "${RANDOM_AWG_H4_MAX}")
    
    for i in "${!H_NAMES[@]}"; do
    local H_NAME="${H_NAMES[$i]}"
    local VALID=0
    
    until [[ ${VALID} == 1 ]]; do
        readHRange "${H_NAME}" "${RANDOM_MINS[$i]}" "${RANDOM_MAXS[$i]}"
        VALID=1
        
        # Check for overlap with all previously defined ranges (skip for first range)
        if (( i > 0 )); then
    for (( j = 0; j < i; j++ )); do
        local PREV_H="${H_NAMES[$j]}"
        local PREV_MIN_VAR="SERVER_AWG_${PREV_H}_MIN"
        local PREV_MAX_VAR="SERVER_AWG_${PREV_H}_MAX"
        local CURR_MIN_VAR="SERVER_AWG_${H_NAME}_MIN"
        local CURR_MAX_VAR="SERVER_AWG_${H_NAME}_MAX"
        
        if rangesOverlap "${!PREV_MIN_VAR}" "${!PREV_MAX_VAR}" "${!CURR_MIN_VAR}" "${!CURR_MAX_VAR}"; then
        echo -e "${ORANGE}${H_NAME} range overlaps with ${PREV_H}. Please enter a non-overlapping range.${NC}"
        VALID=0
        break
        fi
    done
        fi
    done
    done
    
    # Set the final SERVER_AWG_H* variables (combined min-max format for config files)
    SERVER_AWG_H1="${SERVER_AWG_H1_MIN}-${SERVER_AWG_H1_MAX}"
    SERVER_AWG_H2="${SERVER_AWG_H2_MIN}-${SERVER_AWG_H2_MAX}"
    SERVER_AWG_H3="${SERVER_AWG_H3_MIN}-${SERVER_AWG_H3_MAX}"
    SERVER_AWG_H4="${SERVER_AWG_H4_MIN}-${SERVER_AWG_H4_MAX}"
}

# Helper function to convert a single H value to range format if needed
# Validates that the value is numeric and within bounds [5-2147483647]
#
# Return codes (non-standard to convey conversion status):
#   0 = CONVERTED:    Conversion was needed and successful
#   1 = NO_CHANGE:    No conversion needed (empty or already valid range format)
#   2 = INVALID:      Validation failed (caller should regenerate the value)
function convertHToRangeIfNeeded() {
    local VAR_NAME=$1
    local VALUE=${!VAR_NAME}
    
    # No conversion needed if empty
    if [[ -z "${VALUE}" ]]; then
    return 1  # NO_CHANGE
    fi
    
    if [[ "${VALUE}" =~ ^[0-9]+-[0-9]+$ ]]; then
    # Already in range format - validate the range
    local RANGE_MIN RANGE_MAX
    if parseRange "${VALUE}" "RANGE_MIN" "RANGE_MAX"; then
        if validateRange "${RANGE_MIN}" "${RANGE_MAX}" 5 2147483647; then
    return 1  # NO_CHANGE (valid range format)
        fi
    fi
    return 2  # INVALID (malformed range)
    fi
    
    # Single value - validate it's numeric and within bounds
    if [[ "${VALUE}" =~ ^[0-9]+$ ]]; then
    # Force base-10 interpretation to avoid octal issues
    local NUM_VALUE=$((10#${VALUE}))
    if (( NUM_VALUE >= 5 )) && (( NUM_VALUE <= 2147483647 )); then
        # Valid single value - convert to range format
        printf -v "$VAR_NAME" '%s' "${NUM_VALUE}-${NUM_VALUE}"
        return 0  # CONVERTED
    fi
    fi
    
    return 2  # INVALID (non-numeric or out of bounds)
}

function readJminAndJmax() {
    SERVER_AWG_JMIN=0
    SERVER_AWG_JMAX=0
    until [[ ${SERVER_AWG_JMIN} =~ ^[0-9]+$ ]] && (( ${SERVER_AWG_JMIN} >= 1 )) && (( ${SERVER_AWG_JMIN} <= 1280 )); do
    read -rp "Server AmneziaWG Jmin [1-1280]: " -e -i 50 SERVER_AWG_JMIN
    done
    until [[ ${SERVER_AWG_JMAX} =~ ^[0-9]+$ ]] && (( ${SERVER_AWG_JMAX} >= 1 )) && (( ${SERVER_AWG_JMAX} <= 1280 )); do
    read -rp "Server AmneziaWG Jmax [1-1280]: " -e -i 1000 SERVER_AWG_JMAX
    done
}

function generateS1AndS2() {
    RANDOM_AWG_S1=$(shuf -i15-150 -n1)
    RANDOM_AWG_S2=$(shuf -i15-150 -n1)
}

function readS1AndS2() {
    SERVER_AWG_S1=0
    SERVER_AWG_S2=0
    until [[ ${SERVER_AWG_S1} =~ ^[0-9]+$ ]] && (( ${SERVER_AWG_S1} >= 15 )) && (( ${SERVER_AWG_S1} <= 150 )); do
    read -rp "Server AmneziaWG S1 [15-150]: " -e -i "${RANDOM_AWG_S1}" SERVER_AWG_S1
    done
    until [[ ${SERVER_AWG_S2} =~ ^[0-9]+$ ]] && (( ${SERVER_AWG_S2} >= 15 )) && (( ${SERVER_AWG_S2} <= 150 )); do
    read -rp "Server AmneziaWG S2 [15-150]: " -e -i "${RANDOM_AWG_S2}" SERVER_AWG_S2
    done
}

function generateS3AndS4() {
    RANDOM_AWG_S3=$(shuf -i15-150 -n1)
    RANDOM_AWG_S4=$(shuf -i15-150 -n1)
}

function readS3AndS4() {
    SERVER_AWG_S3=0
    SERVER_AWG_S4=0
    until [[ ${SERVER_AWG_S3} =~ ^[0-9]+$ ]] && (( ${SERVER_AWG_S3} >= 15 )) && (( ${SERVER_AWG_S3} <= 150 )); do
    read -rp "Server AmneziaWG S3 [15-150]: " -e -i "${RANDOM_AWG_S3}" SERVER_AWG_S3
    done
    until [[ ${SERVER_AWG_S4} =~ ^[0-9]+$ ]] && (( ${SERVER_AWG_S4} >= 15 )) && (( ${SERVER_AWG_S4} <= 150 )); do
    read -rp "Server AmneziaWG S4 [15-150]: " -e -i "${RANDOM_AWG_S4}" SERVER_AWG_S4
    done
}

# Function to read I1-I5 parameters
function readIParams() {
    # Default value for I1
    DEFAULT_I1="<b 0x084481800001000300000000077469636b65747306776964676574096b696e6f706f69736b0272750000010001c00c0005000100000039001806776964676574077469636b6574730679616e646578c025c0390005000100000039002b1765787465726e616c2d7469636b6574732d776964676574066166697368610679616e646578036e657400c05d000100010000001c000457fafe25>"
    
    echo -e "\n${GREEN}I1-I5 Parameters (optional):${NC}"
    echo "These are optional parameters for additional configuration."
    
    # I1 with default value
    read -rp "I1 [default: <b 0x0844...>]: " SERVER_AWG_I1
    if [[ -z "${SERVER_AWG_I1}" ]]; then
        SERVER_AWG_I1="${DEFAULT_I1}"
    fi
    
    # I2 (optional)
    read -rp "I2 (optional, press Enter to skip): " SERVER_AWG_I2
    
    # I3 (optional)
    read -rp "I3 (optional, press Enter to skip): " SERVER_AWG_I3
    
    # I4 (optional)
    read -rp "I4 (optional, press Enter to skip): " SERVER_AWG_I4
    
    # I5 (optional)
    read -rp "I5 (optional, press Enter to skip): " SERVER_AWG_I5
}

# Function to save I parameters to params file
function saveIParams() {
    local PARAMS_FILE="${AMNEZIAWG_DIR}/params"
    local TEMP_FILE="${AMNEZIAWG_DIR}/params.tmp.$$"
    
    # Create a backup
    cp "${PARAMS_FILE}" "${PARAMS_FILE}.bak"
    
    # Update the params file with new I values
    while IFS= read -r line; do
        if [[ "${line}" =~ ^SERVER_AWG_I1= ]]; then
            echo "SERVER_AWG_I1=$(safeQuoteParam "${SERVER_AWG_I1}")"
        elif [[ "${line}" =~ ^SERVER_AWG_I2= ]]; then
            echo "SERVER_AWG_I2=$(safeQuoteParam "${SERVER_AWG_I2}")"
        elif [[ "${line}" =~ ^SERVER_AWG_I3= ]]; then
            echo "SERVER_AWG_I3=$(safeQuoteParam "${SERVER_AWG_I3}")"
        elif [[ "${line}" =~ ^SERVER_AWG_I4= ]]; then
            echo "SERVER_AWG_I4=$(safeQuoteParam "${SERVER_AWG_I4}")"
        elif [[ "${line}" =~ ^SERVER_AWG_I5= ]]; then
            echo "SERVER_AWG_I5=$(safeQuoteParam "${SERVER_AWG_I5}")"
        else
            echo "${line}"
        fi
    done < "${PARAMS_FILE}" > "${TEMP_FILE}"
    
    # Check if I parameters are missing in the file and add them
    if ! grep -q "^SERVER_AWG_I1=" "${TEMP_FILE}"; then
        echo "SERVER_AWG_I1=$(safeQuoteParam "${SERVER_AWG_I1}")" >> "${TEMP_FILE}"
    fi
    if ! grep -q "^SERVER_AWG_I2=" "${TEMP_FILE}" && [[ -n "${SERVER_AWG_I2}" ]]; then
        echo "SERVER_AWG_I2=$(safeQuoteParam "${SERVER_AWG_I2}")" >> "${TEMP_FILE}"
    fi
    if ! grep -q "^SERVER_AWG_I3=" "${TEMP_FILE}" && [[ -n "${SERVER_AWG_I3}" ]]; then
        echo "SERVER_AWG_I3=$(safeQuoteParam "${SERVER_AWG_I3}")" >> "${TEMP_FILE}"
    fi
    if ! grep -q "^SERVER_AWG_I4=" "${TEMP_FILE}" && [[ -n "${SERVER_AWG_I4}" ]]; then
        echo "SERVER_AWG_I4=$(safeQuoteParam "${SERVER_AWG_I4}")" >> "${TEMP_FILE}"
    fi
    if ! grep -q "^SERVER_AWG_I5=" "${TEMP_FILE}" && [[ -n "${SERVER_AWG_I5}" ]]; then
        echo "SERVER_AWG_I5=$(safeQuoteParam "${SERVER_AWG_I5}")" >> "${TEMP_FILE}"
    fi
    
    mv "${TEMP_FILE}" "${PARAMS_FILE}"
    rm -f "${PARAMS_FILE}.bak"
    
    echo -e "${GREEN}I parameters saved successfully${NC}"
}

# Function to update I parameters in server config and all client configs
function updateAllIConfigs() {
    local UPDATED=0
    
    echo -e "${GREEN}Updating I parameters in server configuration...${NC}"
    
    for param in I1 I2 I3 I4 I5; do
        local val=""
        case $param in
            I1) val="${SERVER_AWG_I1}" ;;
            I2) val="${SERVER_AWG_I2}" ;;
            I3) val="${SERVER_AWG_I3}" ;;
            I4) val="${SERVER_AWG_I4}" ;;
            I5) val="${SERVER_AWG_I5}" ;;
        esac
        
        if [[ -n "$val" && "$val" != "''" ]]; then
            if grep -q "^$param = " "${SERVER_AWG_CONF}"; then
                sed -i "s|^$param = .*|$param = $val|" "${SERVER_AWG_CONF}"
            else
                # Find last I parameter or H4 for insertion
                local anchor=""
                for ap in H4 I1 I2 I3 I4; do
                    if grep -q "^$ap = " "${SERVER_AWG_CONF}"; then
                        anchor="$ap"
                    fi
                done
                if [[ -n "$anchor" ]]; then
                    sed -i "/^$anchor = .*/a $param = $val" "${SERVER_AWG_CONF}"
                else
                    echo "$param = $val" >> "${SERVER_AWG_CONF}"
                fi
            fi
            UPDATED=1
        else
            sed -i "/^$param = /d" "${SERVER_AWG_CONF}"
        fi
    done
    
    if [[ $UPDATED -eq 1 ]]; then
        echo -e "${GREEN}Server configuration updated.${NC}"
    else
        echo -e "${YELLOW}No I parameters set, skipping.${NC}"
    fi
    
    # Update all client configurations
    local CLIENTS=$(grep -E "^### Client" "${SERVER_AWG_CONF}" | cut -d ' ' -f 3)
    local CLIENT_COUNT=0
    
    for CLIENT in $CLIENTS; do
        local CONF_PATH="/opt/awg-web/clients/${CLIENT}.conf"
        if [[ -f "$CONF_PATH" ]]; then
            for param in I1 I2 I3 I4 I5; do
                local val=$(grep "^$param = " "${SERVER_AWG_CONF}" | cut -d= -f2 | xargs)
                if [[ -n "$val" && "$val" != "''" ]]; then
                    if grep -q "^$param = " "$CONF_PATH"; then
                        sed -i "s|^$param = .*|$param = $val|" "$CONF_PATH"
                    else
                        echo "$param = $val" >> "$CONF_PATH"
                    fi
                fi
            done
            ((CLIENT_COUNT++))
        fi
    done
    echo -e "${GREEN}Updated $CLIENT_COUNT client configs${NC}"
}

function showClientQR() {
    NUMBER_OF_CLIENTS=$(grep -c -E "^### Client" "${SERVER_AWG_CONF}")
    if [[ ${NUMBER_OF_CLIENTS} -eq 0 ]]; then
        echo ""
        echo "You have no existing clients!"
        exit 1
    fi

    echo ""
    echo "Select the client to show QR code"
    grep -E "^### Client" "${SERVER_AWG_CONF}" | cut -d ' ' -f 3 | nl -s ') '
    
    local CLIENT_NUMBER=""
    local PROMPT="Select client [1-${NUMBER_OF_CLIENTS}]: "
    
    echo -n "$PROMPT"
    
    while true; do
        read -s -n 1 KEY
        
        if [[ -z "$KEY" ]]; then
            echo -en "\r\033[K$PROMPT"
            continue
        fi
        
        if [[ "$KEY" =~ [0-9] ]]; then
            CLIENT_NUMBER="$KEY"
            echo -n "$KEY"
            
            while true; do
                read -s -n 1 -t 0.5 NEXT_KEY
                if [[ -z "$NEXT_KEY" ]]; then
                    break
                fi
                if [[ "$NEXT_KEY" =~ [0-9] ]]; then
                    CLIENT_NUMBER="${CLIENT_NUMBER}${NEXT_KEY}"
                    echo -n "$NEXT_KEY"
                else
                    break
                fi
            done
            
            if [[ ${CLIENT_NUMBER} -ge 1 && ${CLIENT_NUMBER} -le ${NUMBER_OF_CLIENTS} ]]; then
                echo ""
                break
            else
                echo -e "\r\033[K${PROMPT}Please enter a number between 1 and ${NUMBER_OF_CLIENTS}.\n$PROMPT"
                CLIENT_NUMBER=""
            fi
        else
            echo -e "\r\033[K${PROMPT}Please enter a number.\n$PROMPT"
        fi
    done

    CLIENT_NAME=$(grep -E "^### Client" "${SERVER_AWG_CONF}" | cut -d ' ' -f 3 | sed -n "${CLIENT_NUMBER}"p)

    local CONF_PATH="/opt/awg-web/clients/${CLIENT_NAME}.conf"
    if [[ -f "$CONF_PATH" ]]; then
        echo ""
        echo -e "${GREEN}========================================${NC}"
        echo -e "${GREEN}Client: ${CLIENT_NAME}${NC}"
        echo -e "${GREEN}Config file: $CONF_PATH${NC}"
        echo -e "${GREEN}========================================${NC}"
        echo ""
        echo -e "${GREEN}Here is your client config file as a QR Code for client ${CLIENT_NAME}:${NC}\n"
        qrencode -t ansiutf8 -l L <"$CONF_PATH"
        echo ""
        echo -e "${GREEN}========================================${NC}"
        echo -e "${GREEN}Client: ${CLIENT_NAME}${NC}"
        echo -e "${GREEN}Config file: $CONF_PATH${NC}"
        echo -e "${GREEN}========================================${NC}"
    else
        echo -e "${RED}Client config file not found!${NC}"
        echo -e "${YELLOW}Looked for: $CONF_PATH${NC}"
    fi
}
function backupSettings() {
    echo ""
    echo "Creating a backup of all AmneziaWG settings..."

    # Create backup directory if it doesn't exist
    BACKUP_DIR="/etc/amnezia/backups"
    mkdir -p "${BACKUP_DIR}"

    # Create a timestamped backup file
    BACKUP_FILE="${BACKUP_DIR}/amneziawg_backup_$(date +%Y%m%d_%H%M%S).tar.gz"
    tar -czf "${BACKUP_FILE}" -C "${AMNEZIAWG_DIR}" .

    echo -e "${GREEN}Backup created successfully: ${BACKUP_FILE}${NC}"
}

function restoreSettings() {
    echo ""
    echo "Положи ФАЙЛ БЭКАПА в /etc/amnezia/backups/"
    echo ""
    echo "Restoring AmneziaWG settings from a backup..."

    BACKUP_DIR="/etc/amnezia/backups"
    if [[ ! -d "${BACKUP_DIR}" ]]; then
        echo -e "${RED}No backups found in ${BACKUP_DIR}${NC}"
        return
    fi

    # List available backups
    echo "Available backups:"
    local backups=($(ls "${BACKUP_DIR}"/*.tar.gz 2>/dev/null))
    if [[ ${#backups[@]} -eq 0 ]]; then
        echo -e "${RED}No backups found in ${BACKUP_DIR}${NC}"
        return
    fi

    for i in "${!backups[@]}"; do
        echo "  $((i+1))) ${backups[$i]}"
    done

    # Prompt user to select a backup
    until [[ ${BACKUP_INDEX} =~ ^[0-9]+$ && ${BACKUP_INDEX} -ge 1 && ${BACKUP_INDEX} -le ${#backups[@]} ]]; do
        read -rp "Select a backup to restore [1-${#backups[@]}]: " BACKUP_INDEX
    done

    SELECTED_BACKUP="${backups[$((BACKUP_INDEX-1))]}"

    # Restore from the selected backup
    echo "Restoring from ${SELECTED_BACKUP}..."
    tar -xzf "${SELECTED_BACKUP}" -C "${AMNEZIAWG_DIR}" --overwrite

    echo -e "${GREEN}Settings restored successfully from ${SELECTED_BACKUP}${NC}"
}

# ИСПРАВЛЕННАЯ ФУНКЦИЯ manageMenu

function loadParams() {
    local PARAMS_FILE="${AMNEZIAWG_DIR}/params"
    if [[ -f "$PARAMS_FILE" ]]; then
        source "$PARAMS_FILE"
        SERVER_AWG_CONF="${AMNEZIAWG_DIR}/${SERVER_AWG_NIC}.conf"
    else
        echo -e "${RED}Params file not found at $PARAMS_FILE${NC}"
        exit 1
    fi
}
function manageMenu() {
    local WEB_DIR="/opt/awg-web"
    local AGENTS_DIR="$WEB_DIR/agents"

    while true; do
        clear
        local AWG_S
        if ip -br link show awg0 2>/dev/null | grep -q "UP"; then AWG_S="active"; else AWG_S=$(systemctl is-active awg-quick@awg0 2>/dev/null || echo inactive); fi
        local WEB_S=$(systemctl is-active awg-web 2>/dev/null || echo inactive)
        local CC=$(grep -c "^### Client" "$SERVER_AWG_CONF" 2>/dev/null || echo 0)
        echo "============================================"
        echo "  AmneziaWG 2.0 Manager"
        echo "  https://github.com/potap1978"
        echo "============================================"
        echo "  AWG: $AWG_S  |  Panel: $WEB_S  |  Clients: $CC"
        echo "============================================"
        echo "   1) Add a new user"
        echo "   2) List all users"
        echo "   3) Revoke existing user"
        echo "   4) Show client QR"
        echo "   5) Change I1-I5 parameters"
        echo "   6) --- Web Panel ---"
        echo "   7) Build agent (.exe)"
        echo "   8) Change web password"
        echo "   9) Change web port"
        echo "  10) Certificate (Let's Encrypt / self-signed)"
        echo "  11) Restart services (AWG / Panel / nginx)"
        echo "  12) View logs"
        echo "  13) Backup / Restore settings"
        echo "  14) Uninstall AmneziaWG"
        echo "   0) Exit"
        echo ""
        read -rp "Select [0-14]: " MENU_OPTION
        
        case "${MENU_OPTION}" in
        1) newClient ;;
        2) listClients ;;
        3) revokeClient ;;
        4) showClientQR ;;
        5) changeIParams ;;
        6) manage_web_panel ;;
        7) manage_build_agent ;;
        8) change_web_password ;;
        9) change_web_port ;;
        10) manage_certificate ;;
        11) manage_restart ;;
        12) manage_logs ;;
        13) manage_backup ;;
        14) manage_uninstall ;;
        0) exit 0 ;;
        *) warn "Invalid option" ;;
        esac
        
        echo ""
        read -rp "Press Enter to continue..." _
    done
}

# ---------- API helper (console menu → web panel API) ----------
API_BASE="https://127.0.0.1:8585"
WEB_USER_CACHE="${WEB_USER_CACHE:-}"
WEB_PASS_CACHE="${WEB_PASS_CACHE:-}"

api_ask_creds() {
    if [ -z "$WEB_PASS_CACHE" ]; then
        WEB_USER_CACHE=$(grep '^WEB_USER=' "$AMNEZIAWG_DIR/params" 2>/dev/null | cut -d"'" -f2)
        WEB_PASS_CACHE=$(grep '^WEB_PASS=' "$AMNEZIAWG_DIR/params" 2>/dev/null | cut -d"'" -f2)
        [ -z "$WEB_USER_CACHE" ] && WEB_USER_CACHE="admin"
        # if still empty (params missing), ask once
        if [ -z "$WEB_PASS_CACHE" ]; then
            read -rsp "Web panel password: " WEB_PASS_CACHE; echo
            # save to params so we don't ask again next time
            if [ -n "$WEB_PASS_CACHE" ] && [ -f "$AMNEZIAWG_DIR/params" ]; then
                grep -q '^WEB_USER=' "$AMNEZIAWG_DIR/params" || echo "WEB_USER='$WEB_USER_CACHE'" >> "$AMNEZIAWG_DIR/params"
                grep -q '^WEB_PASS=' "$AMNEZIAWG_DIR/params" && sed -i "s|^WEB_PASS=.*|WEB_PASS='$WEB_PASS_CACHE'|" "$AMNEZIAWG_DIR/params" || echo "WEB_PASS='$WEB_PASS_CACHE'" >> "$AMNEZIAWG_DIR/params"
            fi
        fi
    fi
}

api_post() { curl -s -k -u "$WEB_USER_CACHE:$WEB_PASS_CACHE" -X POST "$API_BASE$1" "${@:2}"; }
api_get()  { curl -s -k -u "$WEB_USER_CACHE:$WEB_PASS_CACHE" "$API_BASE$1"; }
api_del()  { curl -s -k -u "$WEB_USER_CACHE:$WEB_PASS_CACHE" -X DELETE "$API_BASE$1"; }

printClients() {
    echo "--- Clients ---"
    CLIENT_NAMES=()
    while IFS= read -r nm; do
        [ -z "$nm" ] && continue
        CLIENT_NAMES+=("$nm")
    done < <(api_get "/api/status" | python3 -c "import sys,json
try:
    d=json.load(sys.stdin)
    for c in d.get('clients',[]): print(c.get('name'))
except Exception:
    pass" 2>/dev/null)
    if [ ${#CLIENT_NAMES[@]} -eq 0 ]; then
        echo "  (no clients)"
    else
        local i=1
        for nm in "${CLIENT_NAMES[@]}"; do
            echo "  $i) $nm"
            i=$((i+1))
        done
    fi
    echo ""
}

selectClient() {
    # reads a number from user, sets global CLIENT_SEL to the chosen name
    CLIENT_SEL=""
    local n=${#CLIENT_NAMES[@]}
    [ "$n" -eq 0 ] && return
    read -rp "Select client number: " num
    if [[ "$num" =~ ^[0-9]+$ ]] && [ "$num" -ge 1 ] && [ "$num" -le "$n" ]; then
        CLIENT_SEL="${CLIENT_NAMES[$((num-1))]}"
    fi
}

newClient() {
    api_ask_creds
    read -rp "Client name: " name
    [ -z "$name" ] && return
    local out=$(api_post "/api/clients" -H "Content-Type: application/json" -d "{\"name\":\"$name\"}")
    echo "$out" | grep -q "error" && err "$(echo "$out" | head -c 200)" || ok "Client '$name' created"
    printClients
}

listClients() {
    api_ask_creds
    printClients
}

revokeClient() {
    api_ask_creds
    printClients
    selectClient
    [ -z "$CLIENT_SEL" ] && return
    local name="$CLIENT_SEL"
    local out=$(api_del "/api/clients/$name")
    echo "$out" | grep -q "error" && err "$(echo "$out" | head -c 200)" || ok "Client '$name' revoked"
    printClients
}

showClientQR() {
    api_ask_creds
    printClients
    selectClient
    [ -z "$CLIENT_SEL" ] && return
    local name="$CLIENT_SEL"
    local cfg=$(api_get "/api/clients/$name/config/download")
    if echo "$cfg" | grep -q "error\|<!DOCTYPE"; then err "Config not found"; return; fi
    echo "$cfg" > "/tmp/${name}.conf"
    if command -v qrencode >/dev/null; then qrencode -t ANSIUTF8 -r "/tmp/${name}.conf"; else echo "$cfg"; fi
    echo "Config saved: /tmp/${name}.conf"
}

changeIParams() {
    local conf="$AMNEZIAWG_DIR/awg0.conf"
    [ ! -f "$conf" ] && err "awg0.conf not found" && return
    echo "--- Current I1-I5 ---"
    grep -E "^I[0-9] " "$conf" | sed 's/= /=/'
    echo ""
    read -rp "New I1 (Enter=keep): " i1
    read -rp "New I2 (Enter=keep): " i2
    read -rp "New I3 (Enter=keep): " i3
    read -rp "New I4 (Enter=keep): " i4
    read -rp "New I5 (Enter=keep): " i5
    [ -n "$i1" ] && sed -i "s|^I1 = .*|I1 = $i1|" "$conf"
    for v in 2 3 4 5; do
        local val="${!v}"
        if [ -n "$val" ]; then
            if grep -q "^I$v = " "$conf"; then sed -i "s|^I$v = .*|I$v = $val|" "$conf"; else echo "I$v = $val" >> "$conf"; fi
        fi
    done
    echo "Restarting awg0 with new params..."
    awg-quick down awg0 2>/dev/null || true
    awg-quick up "$conf" 2>&1 | tail -3
    ok "I1-I5 updated"
}

manage_web_panel() {
    echo ""
    echo "--- Web Panel Status ---"
    systemctl status awg-web --no-pager -l 2>/dev/null | head -10
    echo ""
    echo "Web: https://$(grep "^SERVER_PUB_IP" "$AMNEZIAWG_DIR/params" 2>/dev/null | cut -d= -f2 | tr -d "'"):8585/"
    echo "Clients dir: /opt/awg-web/clients/"
    echo "Agents dir: /opt/awg-web/agents/"
    
    read -rp "Restart web panel? [y/N]: " ans
    if [[ "$ans" =~ ^[Yy] ]]; then
        systemctl restart awg-web
        ok "Panel restarted"
    fi
}

manage_build_agent() {
    echo ""
    api_ask_creds
    printClients
    selectClient
    [ -z "$CLIENT_SEL" ] && return
    local name="$CLIENT_SEL"
    local conf_path="/opt/awg-web/clients/${name}.conf"
    if [ ! -f "$conf_path" ]; then err "Config not found at $conf_path"; return; fi
    buildAgentFor "$name" "$conf_path"
}

change_web_password() {
    echo ""
    echo "--- Change Web Password ---"
    read -rp "New username (Enter=keep): " NEW_USER
    read -rp "New password (Enter=auto): " NEW_PASS
    [ -z "$NEW_PASS" ] && NEW_PASS=$(tr -dc 'a-zA-Z0-9' < /dev/urandom 2>/dev/null | head -c 16 || echo "pass$(date +%s)")
    [ -z "$NEW_USER" ] && [ -f "/etc/nginx/.htpasswd" ] && NEW_USER=$(head -1 "/etc/nginx/.htpasswd" | cut -d: -f1)
    [ -z "$NEW_USER" ] && NEW_USER="admin"
    echo "$NEW_USER:$(openssl passwd -apr1 "$NEW_PASS")" > "/etc/nginx/.htpasswd"
    systemctl reload nginx 2>/dev/null || true
    echo -e "${GREEN}Updated: $NEW_USER / $NEW_PASS${NC}"
}

change_web_port() {
    echo ""
    echo "--- Change Web Port ---"
    echo "Current external HTTPS ports: 443, 8585 (both proxy to internal 8586)"
    read -rp "New external HTTPS port [8585]: " NEW_PORT
    [ -z "$NEW_PORT" ] && NEW_PORT="8585"
    if [[ ! "$NEW_PORT" =~ ^[0-9]+$ ]] || [ "$NEW_PORT" -lt 1 ] || [ "$NEW_PORT" -gt 65535 ]; then
        err "Invalid port"; return
    fi
    sed -i "s/listen 8585 ssl/listen $NEW_PORT ssl/g" /etc/nginx/sites-available/awg-web
    nginx -t && systemctl reload nginx && ok "Port changed to $NEW_PORT" || err "nginx config error"
    echo "Web: https://$(grep "^SERVER_PUB_IP" "$AMNEZIAWG_DIR/params" 2>/dev/null | cut -d= -f2 | tr -d "'"):$NEW_PORT/"
}

manage_certificate() {
    echo ""
    echo "1) Let's Encrypt (domain)"
    echo "2) Let's Encrypt (IP — via acme.sh)"
    echo "3) Self-signed"
    read -rp "Choice [1-3]: " cc
    case "$cc" in
        1)
            read -rp "Domain: " CD; [ -z "$CD" ] && return
            read -rp "Email [admin@$CD]: " CE; CE="${CE:-admin@$CD}"
            systemctl stop nginx 2>/dev/null || true
            certbot certonly --standalone -d "$CD" --non-interactive --agree-tos --email "$CE" 2>&1 || true
            systemctl start nginx 2>/dev/null || true
            if [ -f "/etc/letsencrypt/live/$CD/fullchain.pem" ]; then ok "Certificate for $CD"; else warn "Failed"; fi
            nginx -t && systemctl reload nginx
            ;;
        2)
            read -rp "IP: " CI; CI="${CI:-$(curl -s ifconfig.me)}"
            [ -z "$CI" ] && return
            read -rp "Email: " CE; [ -z "$CE" ] && { err "Email required"; return; }
            [ ! -f ~/.acme.sh/acme.sh ] && curl -s https://get.acme.sh | sh -s email="$CE"
            systemctl stop nginx 2>/dev/null || true
            ~/.acme.sh/acme.sh --issue -d "$CI" --standalone --server letsencrypt --days 6 --httpport 80 --force 2>&1 || true
            systemctl start nginx 2>/dev/null || true
            if [ -d "$HOME/.acme.sh/${CI}" ]; then
                mkdir -p /etc/nginx/ssl
                ~/.acme.sh/acme.sh --install-cert -d "$CI" --key-file /etc/nginx/ssl/server.key --fullchain-file /etc/nginx/ssl/server.crt
                ok "Certificate for $CI (6 days, auto-renew)"
            fi
            nginx -t && systemctl reload nginx
            ;;
        3)
            mkdir -p /etc/nginx/ssl
            openssl req -x509 -nodes -days 3650 -newkey rsa:4096 -keyout /etc/nginx/ssl/server.key -out /etc/nginx/ssl/server.crt -subj "/C=RU/CN=$(curl -s ifconfig.me)" 2>/dev/null
            ok "Self-signed (10 years)"
            nginx -t && systemctl reload nginx
            ;;
    esac
}

manage_restart() {
    echo ""
    echo "1) AWG  2) Panel  3) nginx  4) All"
    read -rp "Choice: " rc
    case "$rc" in
        1) systemctl restart awg0; ok "AWG restarted" ;;
        2) systemctl restart awg-web; ok "Panel restarted" ;;
        3) nginx -t && systemctl reload nginx; ok "nginx reloaded" ;;
        4) systemctl restart awg0; systemctl restart awg-web; nginx -t && systemctl reload nginx; ok "All restarted" ;;
    esac
}

manage_logs() {
    echo ""
    echo "1) Panel (last 30)  2) Panel (follow)  3) nginx error"
    read -rp "Choice: " lc
    case "$lc" in
        1) journalctl -u awg-web --no-pager -n 30 -l ;;
        2) journalctl -u awg-web -f ;;
        3) tail -20 /var/log/nginx/error.log 2>/dev/null || echo "No log" ;;
    esac
}

manage_backup() {
    echo ""
    echo "1) Backup  2) Restore"
    read -rp "Choice: " bc
    case "$bc" in
        1) backupSettings ;;
        2) restoreSettings ;;
    esac
}

manage_uninstall() {
    uninstallAmneziaWG
    if [[ ! -e "${AMNEZIAWG_DIR}/params" ]]; then
        echo -e "${GREEN}Uninstalled. Exiting.${NC}"
        exit 0
    fi
}

# ============================================================================
#  WEB PANEL SOURCE FILES (embedded Python)
# ============================================================================
install_web_panel_files() {
    local WEB_DIR="/opt/awg-web"
    local AGENTS_DIR="$WEB_DIR/agents"
    mkdir -p "$WEB_DIR" "$AGENTS_DIR" "$WEB_DIR/templates" "$WEB_DIR/clients" "$WEB_DIR/static"

# ---- awg_manager.py ----
cat > "$WEB_DIR/awg_manager.py" << 'AWGMGR'
import subprocess, os, re, ipaddress, json, secrets, string, time, uuid, base64
from pathlib import Path

AMNEZIAWG_DIR = "/etc/amnezia/amneziawg"
PARAMS_FILE = os.path.join(AMNEZIAWG_DIR, "params")
AGENTS_DIR = "/opt/awg-web/agents"
CLIENTS_DIR = "/opt/awg-web/clients"
WEB_DIR = "/opt/awg-web"

os.makedirs(CLIENTS_DIR, exist_ok=True)
os.makedirs(AGENTS_DIR, exist_ok=True)

def load_params():
    params = {}
    with open(PARAMS_FILE, "r") as f:
        for line in f:
            line = line.strip()
            if "=" in line:
                k, v = line.split("=", 1)
                params[k.strip()] = v.strip().strip("'")
    return params

def run_cmd(cmd):
    if isinstance(cmd, str):
        result = subprocess.run(cmd, shell=True, capture_output=True, text=True)
    else:
        result = subprocess.run(cmd, capture_output=True, text=True)
    return result.stdout.strip(), result.stderr.strip(), result.returncode

def get_awg_dump():
    out, _, _ = run_cmd(["awg", "show", "awg0", "dump"])
    return out

def get_awg_status():
    out, _, _ = run_cmd(["awg", "show", "awg0"])
    return out

def list_clients():
    params = load_params()
    nic = params.get("SERVER_AWG_NIC", "awg0")
    config_path = os.path.join(AMNEZIAWG_DIR, f"{nic}.conf")
    with open(config_path) as f:
        content = f.read()
    dump = get_awg_dump()
    peer_map = {}
    for line in dump.splitlines():
        parts = line.strip().split("\t")
        if len(parts) >= 5:
            pub = parts[0]
            peer_map[pub] = {"endpoint": parts[2], "allowed_ips": parts[3], "handshake": parts[4], "rx": parts[5] if len(parts) > 5 else "0", "tx": parts[6] if len(parts) > 6 else "0"}
    clients = []
    blocks = re.split(r'\n(?=### Client)', content)
    for block in blocks:
        m = re.search(r'### Client (.+)', block)
        if not m: continue
        name = m.group(1).strip()
        pubkey = ""; allowed_ips = ""
        for line in block.splitlines():
            if line.startswith("PublicKey = "): pubkey = line.split("=",1)[1].strip()
            if line.startswith("AllowedIPs = "): allowed_ips = line.split("=",1)[1].strip()
        online = False; handshake_str = "N/A"; transfer = "N/A"
        if pubkey and pubkey in peer_map:
            info = peer_map[pubkey]; hs = info["handshake"]
            if hs and hs != "0":
                try:
                    hs_time = int(hs); now = int(time.time())
                    online = (now - hs_time) < 180
                    handshake_str = time.strftime("%H:%M:%S", time.gmtime(hs_time))
                except: pass
            rx = info.get("rx","0"); tx = info.get("tx","0")
            transfer = f"\u2193{rx}B \u2191{tx}B"
        clients.append({"name":name,"pubkey":pubkey,"allowed_ips":allowed_ips,"online":online,"handshake":handshake_str,"transfer":transfer,
            "has_agent": os.path.exists(f"{AGENTS_DIR}/{name}.exe"),"has_ssh": os.path.exists(f"{AGENTS_DIR}/ssh_{name}.json")})
    return clients, params

def get_next_ip(params):
    used = set()
    nic = params.get("SERVER_AWG_NIC", "awg0")
    config_path = os.path.join(AMNEZIAWG_DIR, f"{nic}.conf")
    with open(config_path) as f:
        for m in re.finditer(r'AllowedIPs = ([\d\.]+)/32', f.read()):
            used.add(m.group(1))
    for i in range(2, 255):
        ip = f"10.99.99.{i}"
        if ip not in used: return ip
    return None

def add_client(name):
    params = load_params()
    nic = params.get("SERVER_AWG_NIC", "awg0")
    config_path = os.path.join(AMNEZIAWG_DIR, f"{nic}.conf")
    with open(config_path) as f:
        if f"### Client {name}" in f.read():
            return False, "Client already exists"
    priv, _, rc1 = run_cmd("awg genkey")
    if rc1 != 0: return False, "Key generation failed"
    priv = priv.strip()
    pub = run_cmd(f"echo '{priv}' | awg pubkey")[0]
    psk = run_cmd("awg genpsk")[0].strip()
    ipv4 = get_next_ip(params)
    if not ipv4: return False, "No free IPs"
    ipv4_last = ipv4.split(".")[3]
    ipv6 = f"fd42:42:42::{ipv4_last}"
    server_pub = params.get("SERVER_PUB_KEY", "")
    jc=params.get("SERVER_AWG_JC","10"); jmin=params.get("SERVER_AWG_JMIN","50"); jmax=params.get("SERVER_AWG_JMAX","1000")
    s1=params.get("SERVER_AWG_S1","26"); s2=params.get("SERVER_AWG_S2","45"); s3=params.get("SERVER_AWG_S3","129"); s4=params.get("SERVER_AWG_S4","21")
    h1=params.get("SERVER_AWG_H1","100-100"); h2=params.get("SERVER_AWG_H2","100-100"); h3=params.get("SERVER_AWG_H3","100-100"); h4=params.get("SERVER_AWG_H4","100-100")
    i1=params.get("SERVER_AWG_I1",""); i2=params.get("SERVER_AWG_I2",""); i3=params.get("SERVER_AWG_I3",""); i4=params.get("SERVER_AWG_I4",""); i5=params.get("SERVER_AWG_I5","")
    dns1=params.get("CLIENT_DNS_1","77.88.8.8"); dns2=params.get("CLIENT_DNS_2","77.88.8.1")
    server_ip=params.get("SERVER_PUB_IP",""); port=params.get("SERVER_PORT","53602")
    client_config = f"""[Interface]
PrivateKey = {priv}
Address = {ipv4}/24,{ipv6}/64
DNS = {dns1},{dns2}
Jc = {jc}
Jmin = {jmin}
Jmax = {jmax}
S1 = {s1}
S2 = {s2}
S3 = {s3}
S4 = {s4}
H1 = {h1}
H2 = {h2}
H3 = {h3}
H4 = {h4}
"""
    if i1: client_config += f"I1 = {i1}\n"
    if i2: client_config += f"I2 = {i2}\n"
    if i3: client_config += f"I3 = {i3}\n"
    if i4: client_config += f"I4 = {i4}\n"
    if i5: client_config += f"I5 = {i5}\n"
    client_config += f"""[Peer]
PublicKey = {server_pub}
PresharedKey = {psk}
AllowedIPs = 10.99.99.0/24, fd42:42:42::/64
Endpoint = {server_ip}:{port}
PersistentKeepalive = 25
"""
    client_conf_path = f"{CLIENTS_DIR}/{name}.conf"
    with open(client_conf_path, "w") as f: f.write(client_config)
    peer_block = f"""
### Client {name}
[Peer]
PublicKey = {pub}
PresharedKey = {psk}
AllowedIPs = {ipv4}/32,{ipv6}/128
"""
    with open(config_path, "a") as f: f.write(peer_block)
    psk_path = os.path.join(AMNEZIAWG_DIR, f"presharedkey-{name}")
    with open(psk_path, "w") as f: f.write(psk)
    subprocess.run(["awg","set",nic,"peer",pub,"preshared-key",psk_path,"allowed-ips",f"{ipv4}/32,{ipv6}/128"], check=True)
    ssh_pass = secrets.token_urlsafe(16)
    ssh_creds = {"host":ipv4.split("/")[0],"port":22,"username":name,"password":ssh_pass}
    with open(f"{AGENTS_DIR}/ssh_{name}.json","w") as f: json.dump(ssh_creds, f)
    return True, {"name":name,"ipv4":ipv4,"ipv6":ipv6,"config_path":client_conf_path,"ssh_password":ssh_pass}

def revoke_client(name):
    params = load_params()
    nic = params.get("SERVER_AWG_NIC", "awg0")
    config_path = os.path.join(AMNEZIAWG_DIR, f"{nic}.conf")
    with open(config_path) as f: content = f.read()
    pattern = re.compile(rf'\n### Client {re.escape(name)}\n\[Peer\].*?(?=\n### Client |\[Interface]|\Z)', re.DOTALL)
    m = pattern.search(content)
    if not m: return False, "Client not found"
    block = m.group(0)
    pubkey_m = re.search(r'PublicKey = (\S+)', block)
    if not pubkey_m: return False, "PublicKey not found"
    pubkey = pubkey_m.group(1)
    subprocess.run(["awg","set",nic,"peer",pubkey,"remove"], check=True)
    content = pattern.sub("", content, count=1)
    content = re.sub(r'\n{3,}', '\n\n', content)
    with open(config_path, "w") as f: f.write(content)
    psk_path = os.path.join(AMNEZIAWG_DIR, f"presharedkey-{name}")
    for path in [f"{CLIENTS_DIR}/{name}.conf", f"{AGENTS_DIR}/{name}.exe", f"{AGENTS_DIR}/ssh_{name}.json", psk_path]:
        try:
            if os.path.exists(path): os.remove(path)
        except: pass
    return True, {"status":"ok","peer_removed":pubkey}

def get_client_config(name, compat=False):
    path = f"{CLIENTS_DIR}/{name}.conf"
    if os.path.exists(path):
        with open(path) as f: content = f.read()
        if compat:
            lines = content.splitlines()
            skip = ("S3","S4","I1","I2","I3","I4","I5")
            lines = [l for l in lines if not any(l.strip().startswith(p) for p in skip)]
            content = "\n".join(lines)
        return content
    return None

def list_agents():
    agents = []
    if os.path.isdir(AGENTS_DIR):
        for fname in os.listdir(AGENTS_DIR):
            if fname.endswith(".exe"):
                name = fname[:-4]; fpath = os.path.join(AGENTS_DIR, fname)
                ssh_path = os.path.join(AGENTS_DIR, f"ssh_{name}.json")
                ssh_data = None
                if os.path.exists(ssh_path):
                    with open(ssh_path) as f: ssh_data = json.load(f)
                agents.append({"client_name":name,"file":fname,"size":os.path.getsize(fpath),"ssh":ssh_data})
    return agents

def get_ssh_creds(client_name):
    path = f"{AGENTS_DIR}/ssh_{client_name}.json"
    if os.path.exists(path):
        with open(path) as f: return json.load(f)
    return None

agent_heartbeats = {}

def register_heartbeat(name, ip):
    agent_heartbeats[name] = {"ip": ip, "last_seen": time.time()}

def get_agent_status_list():
    agents = []; now = time.time()
    for fname in os.listdir(AGENTS_DIR):
        if fname.startswith("ssh_") and fname.endswith(".json"):
            name = fname[4:-5]; creds = get_ssh_creds(name)
            hb = agent_heartbeats.get(name, {}); last_seen = hb.get("last_seen", 0)
            is_online = (now - last_seen) < 60
            agents.append({"name":name,"ip":creds.get("host",hb.get("ip","unknown")) if creds else "unknown","online":is_online,"last_seen":last_seen,"has_exe":os.path.exists(f"{AGENTS_DIR}/{name}.exe")})
    return agents
AWGMGR

# ---- main.py ----
cat > "$WEB_DIR/main.py" << 'MAINPY'
import os, json, time, secrets, threading, subprocess, base64, io, re
from fastapi import FastAPI, Request, HTTPException, Form, Query
from fastapi.responses import HTMLResponse, FileResponse, JSONResponse, Response, RedirectResponse
from pydantic import BaseModel
from awg_manager import *

app = FastAPI(title="AmneziaWG Web Panel")
shared_files = {}; shared_lock = threading.Lock()
agent_links = {}; agent_links_lock = threading.Lock()

def start_cleanup_thread():
    def cleanup():
        while True:
            time.sleep(30); now = time.time()
            with shared_lock:
                expired = [t for t,(f,e) in shared_files.items() if now > e]
                for token in expired:
                    fpath,_ = shared_files.pop(token)
                    try:
                        if os.path.exists(fpath): os.remove(fpath)
                    except: pass
            with agent_links_lock:
                expired_a = [t for t,(f,e) in agent_links.items() if now > e]
                for token in expired_a:
                    fpath,_ = agent_links.pop(token)
                    try:
                        if os.path.exists(fpath): os.remove(fpath)
                    except: pass
    thread = threading.Thread(target=cleanup, daemon=True); thread.start()

@app.on_event("startup")
async def startup(): start_cleanup_thread()

@app.get("/", response_class=HTMLResponse)
async def index():
    html_path = os.path.join(os.path.dirname(__file__), "templates", "index.html")
    with open(html_path, encoding="utf-8") as f:
        return HTMLResponse(content=f.read(), headers={"Cache-Control":"no-store, no-cache, must-revalidate", "Pragma":"no-cache", "Expires":"0"})

@app.get("/api/status")
async def api_status():
    clients, params = list_clients(); awg_out = get_awg_status(); agents = get_agent_status_list()
    interface_info = {}
    for line in awg_out.splitlines():
        if ":" in line: k,v = line.split(":",1); interface_info[k.strip()] = v.strip()
    return {"interface":params.get("SERVER_AWG_NIC","awg0"),"public_ip":params.get("SERVER_PUB_IP",""),
        "port":params.get("SERVER_PORT",""),"public_key":params.get("SERVER_PUB_KEY",""),
        "server_ipv4":params.get("SERVER_AWG_IPV4",""),"status":"running" if "awg0" in awg_out else "stopped",
        "clients":clients,"agents":agents,"interface_info":interface_info}

class ClientCreate(BaseModel): name: str

@app.get("/api/clients")
async def api_list_clients():
    return {"clients": list_clients()}

@app.get("/api/clients/{name}/qr")
async def api_client_qr_alias(name: str):
    return RedirectResponse(f"/api/clients/{name}/config/qr")

@app.post("/api/clients")
async def api_add_client(data: ClientCreate):
    name = data.name.strip()
    if not re.match(r'^[a-zA-Z0-9_-]+$', name) or len(name) > 20: raise HTTPException(400, "Invalid name")
    success, result = add_client(name)
    if not success: raise HTTPException(400, detail=str(result))
    return {"success":True,"client":result}

@app.delete("/api/clients/{name}")
async def api_delete_client(name: str):
    success, result = revoke_client(name)
    if not success: raise HTTPException(404, detail=str(result))
    return {"success":True}

@app.get("/api/clients/{name}/config")
async def api_get_config(name: str, compat: bool = False):
    conf = get_client_config(name, compat=compat)
    if not conf: raise HTTPException(404, detail="Config not found")
    return Response(content=conf, media_type="text/plain")

@app.get("/api/clients/{name}/config/download")
async def api_download_config(name: str):
    conf = get_client_config(name)
    if not conf: raise HTTPException(404, detail="Config not found")
    fpath = f"/tmp/awg0-client-{name}.conf"
    with open(fpath, "w") as f: f.write(conf)
    return FileResponse(fpath, filename=f"awg0-client-{name}.conf", media_type="application/octet-stream")

@app.get("/api/clients/{name}/config/qr")
async def api_client_qr(name: str):
    conf = get_client_config(name)
    if not conf: raise HTTPException(404, detail="Config not found")
    proc = subprocess.run(["qrencode","-s","8","-t","PNG","-o","-"], input=conf.encode(), capture_output=True)
    return Response(content=proc.stdout, media_type="image/png")

build_tasks = {}

@app.post("/api/clients/{name}/agent/build")
async def api_build_agent(name: str, ssh_username: str = Form("admin"), ssh_password: str = Form(None)):
    params = load_params(); conf = get_client_config(name)
    if not conf: raise HTTPException(404, detail="Client config not found")
    if name in build_tasks and build_tasks[name]["status"] == "building":
        raise HTTPException(400, detail="Already building")
    import subprocess as sp; import json as j; import threading
    data = {"client_name":name,"client_config":conf,"params":params,"ssh_username":ssh_username,"ssh_password":ssh_password}
    tf = f"/tmp/build_agent_{name}.json"
    with open(tf,"w") as f: j.dump(data,f)
    build_tasks[name] = {"status":"building","result":None,"error":None}
    def _build():
        try:
            r = sp.run(["python3","/opt/awg-web/build_agent.py",tf], capture_output=True, text=True, timeout=300)
            if r.returncode == 0:
                creds = get_ssh_creds(name)
                build_tasks[name] = {"status":"done","result":{"success":True,"agent":f"{name}.exe","ssh":creds},"error":None}
            else:
                build_tasks[name] = {"status":"error","result":None,"error":r.stderr}
        except Exception as e:
            build_tasks[name] = {"status":"error","result":None,"error":str(e)}
        finally:
            try: os.remove(tf)
            except: pass
    threading.Thread(target=_build, daemon=True).start()
    return {"status":"building","name":name}

@app.get("/api/clients/{name}/agent/status")
async def api_build_status(name: str):
    task = build_tasks.get(name, {"status":"unknown","result":None,"error":None})
    if task["status"] == "done": return task["result"]
    return {"status":task["status"],"error":task["error"]}

@app.get("/api/clients/{name}/agent/download")
async def api_download_agent(name: str):
    agent_path = f"{AGENTS_DIR}/{name}.exe"
    if not os.path.exists(agent_path): raise HTTPException(404, detail="Agent not built")
    return FileResponse(agent_path, filename=f"{name}.exe", media_type="application/octet-stream")
@app.get("/api/clients/{name}/agent/share")
async def api_agent_share(name: str, request: Request):
    agent_path = f"{AGENTS_DIR}/{name}.exe"
    if not os.path.exists(agent_path): raise HTTPException(404, detail="Agent not built")
    token = secrets.token_urlsafe(24)
    import shutil
    tmp = f"/tmp/agent_dl_{token}.exe"
    shutil.copy2(agent_path, tmp)
    expires_at = time.time() + 180
    with agent_links_lock: agent_links[token] = (tmp, expires_at)
    try:
        pub = load_params().get("SERVER_PUB_IP","YOUR_SERVER_IP")
    except Exception:
        pub = "YOUR_SERVER_IP"
    url = f"https://{pub}:8585/api/agentlink/{token}"
    return {"url": url, "token": token, "expires_in": 180, "one_time": True}

@app.get("/api/agentlink/{token}")
async def api_agentlink(token: str):
    with agent_links_lock: data = agent_links.get(token)
    if not data: raise HTTPException(404, detail="Link expired or invalid")
    fpath, expires_at = data
    if time.time() > expires_at:
        with agent_links_lock: agent_links.pop(token, None)
        try: os.remove(fpath)
        except: pass
        raise HTTPException(404, detail="Link expired")
    # one-time: remove token immediately, delete temp file after serving
    with agent_links_lock: agent_links.pop(token, None)
    if not os.path.exists(fpath): raise HTTPException(404, detail="File missing")
    import threading
    def _del():
        try: os.remove(fpath)
        except: pass
    resp = FileResponse(fpath, filename="agent.exe", media_type="application/octet-stream")
    threading.Timer(2.0, _del).start()
    return resp

@app.get("/api/clients/{name}/agent/ssh")
async def api_get_ssh(name: str):
    creds = get_ssh_creds(name)
    if not creds: raise HTTPException(404, detail="SSH credentials not found")
    return creds

@app.get("/api/agents")
async def api_list_agents(): return {"agents": get_agent_status_list()}

@app.delete("/api/agents/{name}")
async def api_delete_agent(name: str):
    for path in [f"{AGENTS_DIR}/{name}.exe",f"{AGENTS_DIR}/ssh_{name}.json"]:
        try:
            if os.path.exists(path): os.remove(path)
        except: pass
    return {"success":True}

WINTUN_DLL_PATH = "/opt/awg-web/wintun.dll"

@app.get("/api/agents/wintun-dll")
async def api_wintun_dll():
    if not os.path.exists(WINTUN_DLL_PATH):
        raise HTTPException(404, detail="wintun.dll not available on server")
    return FileResponse(WINTUN_DLL_PATH, filename="wintun.dll", media_type="application/octet-stream")

@app.post("/api/agents/heartbeat")
async def api_heartbeat(name: str = Form(...), ip: str = Form("")):
    register_heartbeat(name, ip)
    return {"status":"ok"}

@app.post("/api/share")
async def share_file(file: str = Query(...)):
    if not os.path.exists(file): raise HTTPException(404, detail="File not found")
    token = secrets.token_urlsafe(24); expires_at = time.time() + 240
    with shared_lock: shared_files[token] = (file, expires_at)
    return {"url":f"/api/share/{token}","token":token,"expires_in":240}

@app.get("/api/share/{token}")
async def get_shared_file(token: str):
    with shared_lock: data = shared_files.get(token)
    if not data: raise HTTPException(404, detail="Link expired or invalid")
    fpath, expires_at = data
    if time.time() > expires_at:
        with shared_lock: shared_files.pop(token, None)
        try:
            if os.path.exists(fpath): os.remove(fpath)
        except: pass
        raise HTTPException(404, detail="Link expired")
    return FileResponse(fpath, media_type="application/octet-stream")
MAINPY

# ---- build_agent.py ----
cat > "$WEB_DIR/build_agent.py" << 'BUILDAGENT'
#!/usr/bin/env python3
import os, sys, json, base64, subprocess, shutil, secrets, string, re, tempfile, zipfile

def generate_password(length=16):
    return ''.join(secrets.choice(string.ascii_letters + string.digits) for _ in range(length))

def b64_to_hex(s):
    try: return base64.b64decode(s).hex()
    except: return ""

def build_agent(client_name, client_config, params, ssh_username="admin", ssh_password=None):
    try: subprocess.run(["go","version"], capture_output=True, check=True)
    except: print("Go not installed", file=sys.stderr); return False
    if ssh_password is None: ssh_password = generate_password()
    agent_dir = "/opt/awg-web/agent_src"
    if os.path.exists(agent_dir): shutil.rmtree(agent_dir)
    os.makedirs(agent_dir, exist_ok=True)
    priv_key=""; address=""; address_v6=""; dns=""; server_pub=""; preshared=""; endpoint=""; allowed_ips=""
    jc=jmin=jmax=s1=s2=s3=s4="0"; h1=h2=h3=h4="0"; i1=i2=i3=i4=i5=""
    for line in client_config.splitlines():
        line=line.strip()
        if "=" not in line or line.startswith("[") or line.startswith("#"): continue
        k,v=line.split("=",1); k=k.strip(); v=v.strip()
        if k=="PrivateKey": priv_key=v
        elif k=="Address":
            parts=v.split(",")
            if len(parts)>0: address=parts[0].split("/")[0]
            if len(parts)>1: address_v6=parts[1].split("/")[0]
        elif k=="DNS": dns=v
        elif k=="PublicKey": server_pub=v
        elif k=="PresharedKey": preshared=v
        elif k=="Endpoint": endpoint=v
        elif k=="AllowedIPs": allowed_ips=v
        if k=="Jc": jc=v
        elif k=="Jmin": jmin=v
        elif k=="Jmax": jmax=v
        elif k=="S1": s1=v
        elif k=="S2": s2=v
        elif k=="S3": s3=v
        elif k=="S4": s4=v
        elif k=="H1": h1=v
        elif k=="H2": h2=v
        elif k=="H3": h3=v
        elif k=="H4": h4=v
        elif k=="I1": i1=v
        elif k=="I2": i2=v
        elif k=="I3": i3=v
        elif k=="I4": i4=v
        elif k=="I5": i5=v
    server_ip=endpoint.split(":")[0] if ":" in endpoint else params.get("SERVER_PUB_IP","")
    server_port=endpoint.split(":")[1] if ":" in endpoint else params.get("SERVER_PORT","53602")
    def to_dec(v):
        """Convert to decimal; handles scientific notation (3e8 -> 300000000)"""
        try:
            v = v.strip()
            if 'e' in v.lower():
                return str(int(float(v)))
            if v.startswith("0x") or v.startswith("0X"):
                return str(int(v, 16))
            return str(int(v, 10))
        except:
            return v
    def hex_to_dec(v):
        """Convert hex string ('4e'->78); pass decimal through as-is"""
        v = v.strip()
        if any(c in v.lower() for c in 'abcdef'):
            try: return str(int(v, 16))
            except: return v
        return v
    def hex_to_dec_range(v):
        """Convert hex to decimal; handles optional range (1712a9ea -> 387530218, 1a-2b -> 26-43)"""
        try:
            if '-' in v:
                parts = v.split('-')
                return '-'.join(str(int(p.strip(), 16)) for p in parts)
            return str(int(v.strip(), 16))
        except:
            return v
    # j-values: UAPI expects decimal
    jc_dec=to_dec(jc); jmin_dec=to_dec(jmin); jmax_dec=to_dec(jmax)
    # s-values: config stores as hex, UAPI expects decimal
    s1_dec=hex_to_dec(s1); s2_dec=hex_to_dec(s2); s3_dec=hex_to_dec(s3); s4_dec=hex_to_dec(s4)
    # h-values: already decimal in config, UAPI expects decimal
    h1_dec=h1; h2_dec=h2; h3_dec=h3; h4_dec=h4
    def i_to_hex(v):
        if v.startswith("<b ") or v.startswith("<i "):
            # pad odd-length hex to even length (e.g. <b 0> -> <b 00>)
            parts = v.split(' ', 1)
            if len(parts) == 2:
                inner = parts[1].rstrip('>')
                raw = inner[2:] if inner.startswith('0x') else inner
                if len(raw) % 2 != 0:
                    inner = '0' + inner
                v = parts[0] + ' ' + inner + '>'
            return v
        return b64_to_hex(v) or v
    i1_uapi=i_to_hex(i1); i2_uapi=i_to_hex(i2); i3_uapi=i_to_hex(i3); i4_uapi=i_to_hex(i4); i5_uapi=i_to_hex(i5)
    wintun_path="/opt/awg-web/wintun.dll"
    wintun_b64 = ""
    if not os.path.exists(wintun_path):
        with tempfile.NamedTemporaryFile(suffix=".zip", delete=False) as tmp:
            tmp_name = tmp.name
        try:
            dl = subprocess.run(["curl","-sSL","--connect-timeout","10","--max-time","120","-o",tmp_name,"https://www.wintun.net/builds/wintun-0.14.1.zip"],capture_output=True,text=True,timeout=150)
            if dl.returncode == 0 and os.path.getsize(tmp_name) > 100000:
                extract_dir = tempfile.mkdtemp()
                with zipfile.ZipFile(tmp_name) as zf:
                    zf.extractall(extract_dir)
                shutil.move(os.path.join(extract_dir, "wintun/bin/amd64/wintun.dll"), wintun_path)
                shutil.rmtree(extract_dir)
        except Exception as e:
            print(f"wintun download skipped (will be downloaded at runtime): {e}", file=sys.stderr)
        finally:
            try: os.remove(tmp_name)
            except: pass
    if os.path.exists(wintun_path):
        with open(wintun_path,"rb") as f: wintun_b64=base64.b64encode(f.read()).decode()
    uapi_parts=[f"private_key={b64_to_hex(priv_key)}",f"listen_port={server_port}",f"jc={jc_dec}",f"jmin={jmin_dec}",f"jmax={jmax_dec}",
        f"s1={s1_dec}",f"s2={s2_dec}",f"s3={s3_dec}",f"s4={s4_dec}",f"h1={h1_dec}",f"h2={h2_dec}",f"h3={h3_dec}",f"h4={h4_dec}"]
    for i_val in [("i1",i1_uapi),("i2",i2_uapi),("i3",i3_uapi),("i4",i4_uapi),("i5",i5_uapi)]:
        if i_val[1]: uapi_parts.append(f"{i_val[0]}={i_val[1]}")
    uapi_interface="\n".join(uapi_parts)
    uapi_peer_parts=[f"public_key={b64_to_hex(server_pub)}",f"preshared_key={b64_to_hex(preshared)}",f"endpoint={endpoint}",f"persistent_keepalive_interval=25"]
    for ip in allowed_ips.split(","):
        ip=ip.strip()
        if ip: uapi_peer_parts.append(f"allowed_ip={ip}")
    uapi_peer="\n".join(uapi_peer_parts)
    go_code=f'''package main

import (
    "archive/zip"
    "bytes"
    "crypto/ed25519"
    "crypto/rand"
    "crypto/x509"
    "crypto/tls"
    "encoding/base64"
    "encoding/pem"
    "fmt"
    "io"
    "io/ioutil"
    "log"
    "net"
    "net/http"
    "net/url"
    "os"
    "os/exec"
    "os/signal"
    "path/filepath"
    "strings"
    "sync"
    "syscall"
    "time"
    "unsafe"
    "golang.org/x/crypto/ssh"
    "github.com/amnezia-vpn/amneziawg-go/conn"
    "github.com/amnezia-vpn/amneziawg-go/device"
    "github.com/amnezia-vpn/amneziawg-go/tun"
)

const CLIENT_NAME = "{client_name}"
const SERVER_DOMAIN = "{server_ip}"
const SERVER_PORT = "{server_port}"
const SSH_USERNAME = "{ssh_username}"
const SSH_PASSWORD = "{ssh_password}"
const TUN_IP = "{address}"
const TUN_IP_V6 = "{address_v6}"
const DNS = "{dns}"
const TUN_NAME = "awg-{client_name}"
const WINTUN_B64 = `{wintun_b64}`
const UAPI_INTERFACE_CONFIG = `{uapi_interface}`
const UAPI_PEER_CONFIG = `{uapi_peer}`
const ALLOWED_IPS = "{allowed_ips}"

func showError(title, text string) {{
    user32 := syscall.NewLazyDLL("user32.dll")
    msgBox := user32.NewProc("MessageBoxW")
    titlePtr, _ := syscall.UTF16PtrFromString(title)
    textPtr, _ := syscall.UTF16PtrFromString(text)
    msgBox.Call(0, uintptr(unsafe.Pointer(textPtr)), uintptr(unsafe.Pointer(titlePtr)), 0)
}}

func fatalMsg(msg string) {{
    log.Printf("FATAL: %s", msg)
    showError("AmneziaWG Agent", msg)
    time.Sleep(10 * time.Second)
    os.Exit(1)
}}

func downloadWintun(path string, urls []string) error {{
    for _, url := range urls {{
        log.Printf("Trying wintun.dll from %s", url)
        client := &http.Client{{Timeout: 120 * time.Second}}
        resp, err := client.Get(url)
        if err != nil {{ log.Printf("Failed %s: %v", url, err); continue }}
        if resp.StatusCode != 200 {{ resp.Body.Close(); log.Printf("HTTP %d from %s", resp.StatusCode, url); continue }}
        tmpZip := path + ".tmp"
        f, _ := os.Create(tmpZip)
        n, _ := io.Copy(f, resp.Body)
        resp.Body.Close()
        f.Close()
        if n < 100000 {{
            os.Remove(tmpZip)
            log.Printf("Too small (%d bytes) from %s", n, url)
            continue
        }}
        zr, err := zip.OpenReader(tmpZip)
        if err != nil {{ os.Remove(tmpZip); log.Printf("Bad zip from %s: %v", url, err); continue }}
        var found bool
        for _, zf := range zr.File {{
            if zf.Name == "wintun/bin/amd64/wintun.dll" {{
                rc, _ := zf.Open()
                out, _ := os.Create(path)
                io.Copy(out, rc)
                rc.Close(); out.Close()
                found = true
                break
            }}
        }}
        zr.Close()
        os.Remove(tmpZip)
        if found {{ log.Printf("wintun.dll downloaded from %s", url); return nil }}
    }}
    return fmt.Errorf("wintun.dll download failed from all sources")
}}

func ensureWintun(path string) {{
    if _, err := os.Stat(path); err == nil {{ return }}
    serverURL := fmt.Sprintf("http://%s/api/agents/wintun-dll", SERVER_DOMAIN)
    err := downloadWintun(path, []string{{
        serverURL,
        "https://www.wintun.net/builds/wintun-0.14.1.zip",
    }})
    if err != nil {{
        log.Printf("CRITICAL: %v", err)
        msg := fmt.Sprintf("AmneziaWG Agent Error\\n\\nFailed to download wintun.dll.\\n\\nPlease download manually from:\\nhttps://www.wintun.net/builds/wintun-0.14.1.zip\\nand extract wintun.dll next to this .exe\\n\\nLog file: %s\\\\amnezia-agent.log", os.TempDir())
        ioutil.WriteFile(filepath.Join(os.TempDir(), "amnezia-agent-ERROR.txt"), []byte(msg), 0644)
        fatalMsg(fmt.Sprintf("Failed to download wintun.dll: %v", err))
    }}
}}

func main() {{
    logFile, err := os.Create(filepath.Join(os.TempDir(), "amnezia-agent.log"))
    if err != nil {{ logFile = os.Stdout }}
    log.SetOutput(io.MultiWriter(os.Stdout, logFile)); log.SetFlags(log.Ldate|log.Ltime|log.Lshortfile)
    log.Printf("Agent starting for %s", CLIENT_NAME)
    exePath, _ := os.Executable()
    wintunDLLPath := filepath.Join(filepath.Dir(exePath), "wintun.dll")
    if WINTUN_B64 != "" {{
        wintunData, _ := base64.StdEncoding.DecodeString(WINTUN_B64)
        ioutil.WriteFile(wintunDLLPath, wintunData, 0755)
        log.Printf("wintun.dll extracted from embedded data")
    }} else {{
        ensureWintun(wintunDLLPath)
    }}
    tunDevice, err := tun.CreateTUN(TUN_NAME, 1420)
    if err != nil {{ fatalMsg(fmt.Sprintf("CreateTUN failed: %v", err)) }}
    exec.Command("netsh","interface","ip","add","address",TUN_NAME,TUN_IP+"/24").Run()
    exec.Command("netsh","interface","set","interface",TUN_NAME,"admin=enabled").Run()
    exec.Command("netsh","advfirewall","firewall","add","rule","name=AmneziaAgent-SSH","dir=in","action=allow","protocol=tcp","localport=22","profile=any").Run()
    bind := conn.NewDefaultBind()
    dev := device.NewDevice(tunDevice, bind, &device.Logger{{Verbosef:func(format string,args ...interface{{}}){{log.Printf("VERB: "+format,args...)}},Errorf:func(format string,args ...interface{{}}){{log.Printf("ERR: "+format,args...)}}}})
    if err = dev.IpcSet(UAPI_INTERFACE_CONFIG); err != nil {{ fatalMsg(fmt.Sprintf("UAPI interface config failed: %v", err)) }}
    if err = dev.IpcSet(UAPI_PEER_CONFIG); err != nil {{ fatalMsg(fmt.Sprintf("UAPI peer config failed: %v", err)) }}
    dev.Up()
    for _, route := range strings.Split(ALLOWED_IPS, ",") {{
        route = strings.TrimSpace(route)
        if route == "" {{ continue }}
        if strings.Contains(route, ":") {{ exec.Command("netsh","interface","ipv6","add","route",route,TUN_NAME,"metric=1").Run() }} else {{ exec.Command("netsh","interface","ip","add","route","prefix="+route,"interface="+TUN_NAME,"metric=1").Run() }}
    }}
    var wgSync sync.WaitGroup
    wgSync.Add(2)
    go func() {{ defer wgSync.Done(); startSSH() }}()
    go func() {{ defer wgSync.Done(); startHeartbeat() }}()
    sig := make(chan os.Signal, 1)
    signal.Notify(sig, syscall.SIGINT, syscall.SIGTERM); <-sig
    dev.Close(); tunDevice.Close()
}}

func startSSH() {{
    config := &ssh.ServerConfig{{PasswordCallback: func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {{
        if c.User() == SSH_USERNAME && string(pass) == SSH_PASSWORD {{ return nil, nil }}
        return nil, fmt.Errorf("password rejected for %s", c.User())
    }}, ServerVersion: "SSH-2.0-OpenSSH_for_Windows_8.1"}}
    _, priv, err := ed25519.GenerateKey(rand.Reader)
    if err != nil {{ log.Printf("SSH host key failed: %v", err); return }}
    privBytes, _ := x509.MarshalPKCS8PrivateKey(priv)
    pemBlock := pem.EncodeToMemory(&pem.Block{{Type:"PRIVATE KEY",Bytes:privBytes}})
    hostKey, _ := ssh.ParsePrivateKey(pemBlock)
    config.AddHostKey(hostKey)
    var listener net.Listener
    for i:=0; i<20; i++ {{
        listener, err = net.Listen("tcp", TUN_IP+":22")
        if err == nil {{ break }}
        time.Sleep(500*time.Millisecond)
    }}
    if listener == nil {{ log.Printf("SSH bind failed"); return }}
    for {{ conn, err := listener.Accept(); if err != nil {{ continue }}; go handleSSH(conn, config) }}
}}

func handleSSH(conn net.Conn, config *ssh.ServerConfig) {{
    srv, chans, reqs, err := ssh.NewServerConn(conn, config)
    if err != nil {{ return }}; defer srv.Close()
    go ssh.DiscardRequests(reqs)
    for newChannel := range chans {{
        if newChannel.ChannelType() != "session" {{ newChannel.Reject(ssh.UnknownChannelType,"unknown"); continue }}
        channel, requests, err := newChannel.Accept()
        if err != nil {{ continue }}
        go func() {{
            defer channel.Close()
            for req := range requests {{
                switch req.Type {{
                case "exec":
                    req.Reply(true,nil)
                    var payload struct{{Command string `ssh:"command"`}}
                    ssh.Unmarshal(req.Payload,&payload)
                    cmd := exec.Command("cmd.exe","/C",payload.Command)
                    var stdout,stderr bytes.Buffer; cmd.Stdout=&stdout; cmd.Stderr=&stderr
                    exitStatus:=0
                    if err:=cmd.Run(); err!=nil {{ if exitErr,ok:=err.(*exec.ExitError); ok {{ exitStatus=exitErr.ExitCode() }} else {{ exitStatus=1 }} }}
                    channel.Write(stdout.Bytes()); channel.Stderr().Write(stderr.Bytes())
                    channel.SendRequest("exit-status",false,ssh.Marshal(struct{{ExitStatus uint32}}{{uint32(exitStatus)}}))
                case "shell": req.Reply(true,nil); exec.Command("cmd.exe").Run()
                case "pty-req": req.Reply(true,nil)
                default: req.Reply(false,nil)
                }}
            }}
        }}()
    }}
}}

func startHeartbeat() {{
    for {{
        time.Sleep(30*time.Second)
        client := &http.Client{{Transport: &http.Transport{{TLSClientConfig: &tls.Config{{InsecureSkipVerify: true}}}}}}
        resp, err := client.PostForm(fmt.Sprintf("https://%s:8585/api/agents/heartbeat", SERVER_DOMAIN), url.Values{{"name":{{CLIENT_NAME}},"ip":{{TUN_IP}}}})
        if err != nil {{ log.Printf("Heartbeat failed: %v", err) }} else {{ resp.Body.Close(); log.Printf("Heartbeat sent") }}
    }}
}}
'''
    main_go_path=os.path.join(agent_dir,"main.go")
    with open(main_go_path,"w") as f: f.write(go_code)
    go_mod_content='''module amnezia-agent

go 1.21

require (
    github.com/amnezia-vpn/amneziawg-go v0.2.19
    golang.org/x/crypto v0.28.0
)

require (
    github.com/google/btree v1.1.3 // indirect
    golang.org/x/net v0.30.0 // indirect
    golang.org/x/sys v0.26.0 // indirect
)
'''
    with open(os.path.join(agent_dir,"go.mod"),"w") as f: f.write(go_mod_content)
    dl = subprocess.run(["go","mod","download"],cwd=agent_dir,capture_output=True,text=True,timeout=120)
    if dl.returncode != 0:
        print(f"go mod tidy failed: {dl.stderr[:500]}", file=sys.stderr)
        return False
    env=os.environ.copy(); env["GOOS"]="windows"; env["GOARCH"]="amd64"; env["CGO_ENABLED"]="0"
    out_path=f"/opt/awg-web/agents/{client_name}.exe"
    result=subprocess.run(["go","build","-ldflags=-s -w","-o",out_path,"."],cwd=agent_dir,env=env,capture_output=True,text=True,timeout=300)
    if result.returncode!=0: print(f"Build failed: {result.stderr}",file=sys.stderr); return False
    creds={"client_name":client_name,"host":address,"port":22,"username":ssh_username,"password":ssh_password}
    creds_path=f"/opt/awg-web/agents/ssh_{client_name}.json"
    with open(creds_path,"w") as f: json.dump(creds,f)
    print(f"Agent built: {out_path}"); print(f"SSH: {ssh_username} / {ssh_password}")
    return True

if __name__=="__main__":
    if len(sys.argv)<2: print("Usage: build_agent.py <input_json>",file=sys.stderr); sys.exit(1)
    with open(sys.argv[1]) as f: data=json.load(f)
    success=build_agent(data["client_name"],data["client_config"],data["params"],data.get("ssh_username","admin"),data.get("ssh_password",None))
    sys.exit(0 if success else 1)
BUILDAGENT
# ---- index.html ----
cat > "$WEB_DIR/templates/index.html" << 'HTML'
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>AmneziaWG Panel</title>
<style>
* { box-sizing: border-box; margin: 0; padding: 0; }
body { background: #0d1117; color: #c9d1d9; font-family: -apple-system, Segoe UI, Roboto, sans-serif; padding: 20px; }
.container { max-width: 1100px; margin: 0 auto; }
header { display: flex; justify-content: space-between; align-items: center; margin-bottom: 20px; }
h1 { font-size: 1.4em; color: #fff; }
.badge { padding: 8px 16px; border-radius: 20px; font-weight: 600; font-size: 0.9em; }
.badge.online { background: rgba(0,255,136,0.15); color: #00ff88; border: 1px solid rgba(0,255,136,0.3); }
.badge.offline { background: rgba(255,68,68,0.15); color: #ff4444; border: 1px solid rgba(255,68,68,0.3); }
.cards { display: flex; gap: 12px; margin-bottom: 20px; flex-wrap: wrap; }
.card { background: #161b22; border: 1px solid #30363d; border-radius: 8px; padding: 12px 16px; min-width: 120px; }
.card .label { font-size: 0.75em; color: #888; }
.card .value { font-size: 1.1em; color: #fff; margin-top: 4px; }
.card .value.green { color: #00ff88; }
.section { background: #161b22; border: 1px solid #30363d; border-radius: 8px; padding: 16px; margin-bottom: 20px; }
.section h2 { font-size: 1.1em; margin-bottom: 12px; color: #fff; }
input, button { font-family: inherit; }
input[type=text] { background: #0d1117; border: 1px solid #30363d; color: #fff; padding: 8px 12px; border-radius: 6px; }
button { background: #238636; color: #fff; border: none; padding: 8px 14px; border-radius: 6px; cursor: pointer; }
button:hover { background: #2ea043; }
button.danger { background: #da3633; }
button.danger:hover { background: #f85149; }
table { width: 100%; border-collapse: collapse; }
th, td { text-align: left; padding: 8px; border-bottom: 1px solid #30363d; font-size: 0.9em; }
th { color: #888; font-weight: 500; }
.dot-green { color: #00ff88; } .dot-red { color: #ff4444; }
.actions { display: flex; gap: 4px; }
.actions button, .actions a { font-size: 0.8em; padding: 4px 8px; text-decoration: none; display: inline-block; }
.toast { position: fixed; bottom: 20px; right: 20px; background: #30363d; color: #fff; padding: 12px 18px; border-radius: 8px; opacity: 0; transition: opacity 0.3s; max-width: 400px; }
.toast.show { opacity: 1; }
.toast.error { background: #da3633; }
.toast.success { background: #238636; }
.modal { display: none; position: fixed; inset: 0; background: rgba(0,0,0,0.7); }
.modal.active { display: flex; align-items: center; justify-content: center; }
.modal-content { background: #161b22; border: 1px solid #30363d; border-radius: 8px; padding: 20px; max-width: 600px; width: 90%; }
.modal pre { background: #0d1117; padding: 12px; border-radius: 6px; white-space: pre-wrap; word-break: break-all; font-size: 0.85em; margin: 12px 0; }
.modal-close { float: right; background: none; border: none; color: #888; font-size: 1.5em; cursor: pointer; }
</style>
</head>
<body>
<div class="container">
  <header>
    <div><h1>&#9729; AmneziaWG Panel</h1><div style="font-size:0.6em;color:#888;margin-top:2px">Передай привет Потапу!</div></div>
    <div id="serverStatus" class="badge offline">&#9679; Checking...</div>
  </header>
  <div class="cards" id="statsCards"></div>
  <div class="section">
    <h2>&#128101; Clients</h2>
    <div style="margin-bottom:12px"><input type="text" id="clientName" placeholder="Client name..." maxlength="20"><button onclick="addClient()">+ Add Client</button></div>
    <table>
      <thead><tr><th>Name</th><th>IPv4</th><th>Status</th><th>Handshake</th><th>Transfer</th><th>Config</th><th>Agent</th><th>SSH</th><th>Del</th></tr></thead>
      <tbody id="clientsTable"></tbody>
    </table>
  </div>
</div>
<div class="modal" id="modal"><div class="modal-content"><span class="modal-close" onclick="closeModal()">&times;</span><pre id="modalText"></pre></div></div>
<div class="toast" id="toast"></div>
<script>
function toast(msg, type) {
  const t = document.getElementById('toast');
  t.textContent = msg; t.className = 'toast show ' + (type || 'success');
  setTimeout(() => t.className = 'toast', 3000);
}
async function api(url, opts) {
  const r = await fetch(url, opts);
  if (!r.ok) { const e = await r.text(); throw new Error(e.substring(0,200)); }
  return r.json();
}
async function loadStatus() {
  try {
    const d = await api('/api/status');
    const sb = document.getElementById('serverStatus');
    if (d.status === 'running') { sb.className = 'badge online'; sb.innerHTML = '&#9679; Online - ' + d.public_ip + ':' + d.port; }
    else { sb.className = 'badge offline'; sb.innerHTML = '&#9679; Offline'; }
    document.getElementById('statsCards').innerHTML =
      '<div class="card"><div class="label">Interface</div><div class="value">' + d.interface + '</div></div>' +
      '<div class="card"><div class="label">Clients</div><div class="value green">' + d.clients.length + '</div></div>' +
      '<div class="card"><div class="label">Port</div><div class="value green">' + d.port + '</div></div>';
    renderClients(d.clients);
  } catch (e) {
    const sb = document.getElementById('serverStatus');
    sb.className = 'badge offline';
    sb.innerHTML = '&#9679; Error: ' + String(e.message || e).substring(0,80);
  }
}
function renderClients(clients) {
  const tb = document.getElementById('clientsTable');
  tb.innerHTML = '';
  for (const c of clients) {
    const tr = document.createElement('tr');
    tr.innerHTML =
      '<td><strong>' + c.name + '</strong></td>' +
      '<td style="font-family:monospace">' + (c.allowed_ips || '').split(',')[0] + '</td>' +
      '<td class="' + (c.online ? 'dot-green' : 'dot-red') + '">' + (c.online ? '&#9679;' : '&#9679;') + '</td>' +
      '<td>' + (c.handshake || 'N/A') + '</td>' +
      '<td>' + (c.transfer || '-') + '</td>' +
      '<td><a class="badge" style="text-decoration:none" href="/api/clients/' + c.name + '/config/download">&#128229;</a></td>' +
      '<td>' + (c.has_agent
        ? '<a class="badge" style="text-decoration:none" href="/api/clients/' + c.name + '/agent/download">&#128229;</a> ' +
          '<button onclick="shareAgent(\'' + c.name + '\')">&#128279;</button> ' +
          '<button onclick="buildAgent(\'' + c.name + '\')">&#128260;</button>'
        : '<button onclick="buildAgent(\'' + c.name + '\')">&#128736; Build</button>') + '</td>' +
      '<td>' + (c.has_ssh ? '<button onclick="showSSH(\'' + c.name + '\')">&#128273;</button>' : '-') + '</td>' +
      '<td><button class="danger" onclick="delClient(\'' + c.name + '\')">&#128465;</button></td>';
    tb.appendChild(tr);
  }
}
async function addClient() {
  const n = document.getElementById('clientName').value.trim();
  if (!n) return;
  try {
    await api('/api/clients', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ name: n }) });
    document.getElementById('clientName').value = '';
    toast('Client created');
    loadStatus();
  } catch (e) { toast(e.message, 'error'); }
}
async function delClient(n) {
  if (!confirm('Delete ' + n + '?')) return;
  try { await api('/api/clients/' + n, { method: 'DELETE' }); toast('Deleted'); loadStatus(); }
  catch (e) { toast(e.message, 'error'); }
}
async function buildAgent(n) {
  if (!confirm('Build agent for ' + n + '?')) return;
  toast('Building...');
  try {
    await api('/api/clients/' + n + '/agent/build', { method: 'POST' });
    const poll = setInterval(async () => {
      const s = await api('/api/clients/' + n + '/agent/status');
      if (s.status === 'done') { clearInterval(poll); toast('Built! SSH: ' + s.ssh.username + '/' + s.ssh.password); loadStatus(); }
      else if (s.status === 'error') { clearInterval(poll); toast('Build failed: ' + s.error, 'error'); }
    }, 2000);
  } catch (e) { toast(e.message, 'error'); }
}
async function shareAgent(n) {
  try {
    const r = await api('/api/clients/' + n + '/agent/share');
    showModal('🔗 Временная ссылка (3 мин, один раз):\n\n' + r.url + '\n\nСкопировано в буфер.');
    try { await navigator.clipboard.writeText(r.url); } catch (e) {}
  } catch (e) { toast(e.message, 'error'); }
}
async function showSSH(n) {
  try {
    const r = await api('/api/clients/' + n + '/agent/ssh');
    showModal('SSH для ' + n + ':\nUser: ' + r.username + '\nPass: ' + r.password + '\nHost: ' + r.host + '\nPort: ' + r.port);
  } catch (e) { toast(e.message, 'error'); }
}
function showModal(text) { document.getElementById('modalText').textContent = text; document.getElementById('modal').classList.add('active'); }
function closeModal() { document.getElementById('modal').classList.remove('active'); }
loadStatus();
setInterval(loadStatus, 10000);
</script>
</body>
</html>
HTML
    mkdir -p /root/awg-manag
    cat > "/root/awg-manag/AWG_PROMPT.md" << 'PROMPT'
# PROMPT: AmneziaWG Full Stack Project (Ubuntu 24.04 + Windows Agent)

## ⚠️ ЖЁСТКИЕ НЕПРИКАСАЕМЫЕ CONSTRAINTS

Эти правила **ЗАПРЕЩЕНО** нарушать. Они выстраданы часами отладки.

### Constraint 1: ТОЛЬКО AmneziaWG, НИКАКОГО WireGuard

- Никогда не используй `wg`, `wg-quick`, `wireguard` — ни в командах, ни в коде, ни в конфигах.
- Везде: `awg`, `amneziawg`, `AmneziaWG`.
- Даже если кажется, что WireGuard «похож» — он не поддерживает Jc/Jmin/Jmax/S1-S4/H1-H4/I1-I5.
- Конфигурация ядра: `awg set awg0 ...`, а НЕ `wg set`.
- Статус: `awg show`, `awg show awg0`, `awg show all dump`.
- Интерфейс: `awg0`, не `wg0`.

### Constraint 2: AllowedIPs — только подсеть туннеля

```ini
; ПРАВИЛЬНО (всегда)
AllowedIPs = 10.99.99.0/24, fd42:42:42::/64

; ЗАПРЕЩЕНО
AllowedIPs = 0.0.0.0/0, ::/0
```

**Причина**: Агент не должен маршрутизировать весь трафик через VPN, только трафик к другим пирам в подсети. Это VPN для администрирования, а не для прокси всего трафика.

### Constraint 3: Address клиента = /24, НЕ /32

```ini
; ПРАВИЛЬНО (в Address клиентского конфига)
Address = 10.99.99.2/24, fd42:42:42::2/64

; ЗАПРЕЩЕНО (НЕ РАБОТАЕТ на Windows)
Address = 10.99.99.2/32, fd42:42:42::2/128
```

**Причина**: Windows не создаёт connected route для /32 адреса. Без connected route агент не может общаться с сервером через туннель. `/24` заставляет Windows создать маршрут в подсеть.

**Важно**: В `AllowedIPs` в `awg0.conf` сервера — `/32` и `/128`:
```ini
; /etc/amnezia/amneziawg/awg0.conf — тут /32
AllowedIPs = 10.99.99.2/32, fd42:42:42::2/128
```

В клиентском `.conf` — `/24` и `/64`:
```ini
; client.conf — тут /24
Address = 10.99.99.2/24, fd42:42:42::2/64
```

### Constraint 4: amneziawg-go строго v0.2.19

```go
// go.mod — ТОЛЬКО v0.2.19
require github.com/amnezia-vpn/amneziawg-go v0.2.19
```

**Причина**: В v0.2.20+ сломали поддержку AWG 2.0 параметров S3, S4, I1-I5. При попытке использовать новую версию UAPI не принимает эти параметры, соединение не поднимается.

**build_agent.py** принудительно перезаписывает `go.mod` с v0.2.19 независимо от того, что в template.

### Constraint 5: SSH — только пароль, НЕ ключи

```go
// ПРАВИЛЬНО
config := &ssh.ServerConfig{
    PasswordCallback: func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
        if c.User() == username && string(pass) == password {
            return nil, nil
        }
        return nil, fmt.Errorf("auth failed")
    },
}

// НЕ ИСПОЛЬЗОВАТЬ
// PublicKeyCallback — только парольная аутентификация
```

**Причина**: Агент деплоится через веб-панель (скачивание .exe), и пароль передаётся через API. Ключи неудобно встраивать в бинарник.

### Constraint 6: S3, S4, I1-I5 обязательны в UAPI

При конфигурации через UAPI в агенте — передаются **ВСЕ** параметры:
```go
config := fmt.Sprintf(`set=0
private_key=%s
listen_port=%d
jc=%s
jmin=%s
jmax=%s
s1=%s
s2=%s
s3=%s  // обязательно
s4=%s  // обязательно
h1=%s
h2=%s
h3=%s
h4=%s
i1=%s  // обязательно
i2=%s
i3=%s
i4=%s
i5=%s
`, ...)
```

### Constraint 7: Пайпы — только PowerShell -EncodedCommand

**Никогда** не передавай команды с `|` через `ssh.exec_command()` напрямую.

```python
# ЗАПРЕЩЕНО
ssh.exec_command("echo test | Out-Printer 'Printer Name'")
# ↑ Go exec.Command обернёт аргумент в \" → cmd.exe сломает пайп

# ПРАВИЛЬНО
ps_script = "echo test | Out-Printer 'Printer Name'"
encoded = base64.b64encode(ps_script.encode("utf-16le")).decode()
ssh.exec_command(f"powershell -NoProfile -EncodedCommand {encoded}")
```

---

## 🏗 ПОЛНАЯ АРХИТЕКТУРА

### Схема

```
                         ┌─────────────────────────────────────┐
                         │         Ubuntu Server 24.04         │
                         │           198.51.100.1            │
                         │                                     │
  ┌──────────┐           │  ┌─────────┐    ┌───────────────┐   │
  │ Internet │◄──────────┤  │  nginx  │───►│  FastAPI:8586  │   │
  └──────────┘   :443    │  │  :443   │    │  (main.py)     │   │
                  :80    │  │  :80    │    │  + awg_manager │   │
                  :8585  │  │  :8585  │    │               │   │
                         │  └────┬────┘    └───────┬───────┘   │
                         │       │                 │           │
                         │       │          ┌──────▼───────┐  │
                         │       │          │  awg (ядро)  │  │
                         │       │          │  awg0 :53602 │  │
                         │       │          └──────┬───────┘  │
                         │       │                 │           │
                         └───────┼─────────────────┼───────────┘
                                 │                 │
                           AWG tunnel      AWG tunnel
                         10.99.99.0/24    fd42:42:42::/64
                                 │                 │
                         ┌───────┼─────────────────┼───────────┐
                         │       │                 │           │
                         │  ┌────▼─────────────────▼───────┐  │
                         │  │      Windows Agent (.exe)     │  │
                         │  │      wintun + UAPI + SSH     │  │
                         │  │      IP: 10.99.99.2          │  │
                         │  │      SSH порт: 22            │  │
                         │  │      Heartbeat: 30 сек       │  │
                         │  └──────────────────────────────┘  │
                         │         Windows PC                 │
                         └────────────────────────────────────┘
```

### Компоненты

#### 1. AWG Kernel Module (ядро Ubuntu)

Собран из исходников. Создаёт виртуальный сетевой интерфейс `awg0`.

**Команды работы с AWG:**
```bash
# Создание интерфейса
ip link add dev awg0 type awg

# Конфигурация
awg set awg0 private-key /etc/amnezia/amneziawg/privatekey
awg set awg0 listen-port 53602
awg set awg0 jc 10
awg set awg0 jmin 50
awg set awg0 jmax 1000
awg set awg0 s1 26
awg set awg0 s2 45
awg set awg0 s3 129
awg set awg0 s4 21
awg set awg0 h1 "189274651-189274651"     # H1-H4: формат "N-N" или "N"
awg set awg0 h2 "189274651-189274651"
awg set awg0 h3 "189274651-189274651"
awg set awg0 h4 "189274651-189274651"
awg set awg0 i1 "<b ...>"                 # hex-строка
awg set awg0 i2 "<i ...>"                 # hex-строка
awg set awg0 i3 "<i ...>"
awg set awg0 i4 "<i ...>"
awg set awg0 i5 "<i ...>"

# Добавление пира
awg set awg0 peer <pubkey> preshared-key <tmpfile> allowed-ips 10.99.99.2/32,fd42:42:42::2/128

# Удаление пира
awg set awg0 peer <pubkey> remove

# Статус
awg show awg0
awg show all dump

# Up
ip link set awg0 up
ip addr add 10.99.99.1/24 dev awg0
ip addr add fd42:42:42::1/64 dev awg0
```

#### 2. FastAPI веб-панель (Python)

**main.py** — точки входа:
- `@app.on_event("startup")` — проверка awg, загрузка params из /etc/amnezia/amneziawg/params, запуск cleanup thread
- `@app.get("/")` — HTML веб-интерфейс (index.html)
- `@app.get("/api/status")` — статус сервера + список клиентов
- `@app.post("/api/clients")` — создание клиента (делегирует awg_manager.add_client())
- `@app.delete("/api/clients/{name}")` — удаление клиента (awg_manager.revoke_client())
- `@app.get("/api/clients/{name}/config")` — текст конфига
- `@app.get("/api/clients/{name}/config/download")` — скачивание .conf
- `@app.get("/api/clients/{name}/config/qr")` — QR-код PNG
- `@app.post("/api/clients/{name}/agent/build")` — сборка .exe
- `@app.get("/api/clients/{name}/agent/download")` — скачать .exe
- `@app.get("/api/clients/{name}/agent/ssh")` — SSH credentials
- `@app.get("/api/agents")` — список агентов
- `@app.delete("/api/agents/{name}")` — удаление агента
- `@app.post("/api/agents/heartbeat")` — heartbeat от агента (без auth)
- `@app.post("/api/share")` — создание временной ссылки
- `@app.get("/api/share/{token}")` — скачивание по ссылке

**awg_manager.py** — класс AWGManager:
```python
class AWGManager:
    def __init__(self, nic="awg0"):
        self.nic = nic
        self.server_ip = self._get_server_ip()
        self.server_pub = self._get_server_pub()
        self.params = self._load_params()

    def add_client(self, name):        # → dict с данными клиента
    def revoke_client(self, name):     # → {"status":"ok"}
    def get_clients(self):             # → список клиентов
    def get_server_status(self):       # → статус интерфейса
    def _next_ip(self):                # выбор следующего свободного IP
    def _gen_keys(self):               # генерация ключей через awg genkey
    def _load_params(self):            # чтение /etc/amnezia/amneziawg/params
    def _register_peer(self, pub, ps, ips):   # awg set peer
    def _unregister_peer(self, pub):          # awg set peer remove
```

#### 3. Go-агент (.exe для Windows)

**main.go** структура:
```go
package main

import (
    "github.com/amnezia-vpn/amneziawg-go/conn"
    "github.com/amnezia-vpn/amneziawg-go/device"
    "github.com/amnezia-vpn/amneziawg-go/tun"
    "golang.org/x/crypto/ssh"
    // ...
)

// Плейсхолдеры (заменяются build_agent.py):
var clientName = "CLIENT_NAME_PLACEHOLDER"
var serverIP = "SERVER_PUB_IP_PLACEHOLDER"
var serverPort = SERVER_PORT_PLACEHOLDER
var privateKey = "PRIVATE_KEY_PLACEHOLDER"
var presharedKey = "PRESHARED_KEY_PLACEHOLDER"
var address = "ADDRESS_PLACEHOLDER"
var addressV6 = "ADDRESS_V6_PLACEHOLDER"
var dns = "DNS_PLACEHOLDER"
var sshUsername = "SSH_USERNAME_PLACEHOLDER"
var sshPassword = "SSH_PASSWORD_PLACEHOLDER"
var serverPubKey = "SERVER_PUB_KEY_PLACEHOLDER"

// AWG 2.0 параметры (hex):
var jc = "JC_PLACEHOLDER"
var jmin = "JMIN_PLACEHOLDER"
// ... и т.д. до h1-h4, i1-i5

// WINTUN_DLL_BASE64_PLACEHOLDER — встраивается в бинарник

func main() {
    // 1. Создание TUN устройства
    tunDevice, err := amneziawg.NewTunDevice("awg0", 1420)

    // 2. UAPI конфигурация
    uapiSetConfig(...)

    // 3. Установка IP и маски
    setupIP()

    // 4. Маршруты
    setupRoutes()

    // 5. SSH сервер (горутина)
    go startSSH()

    // 6. Heartbeat (горутина)
    go startHeartbeat()

    // 7. Блокировка (ждём сигнала)
    select {}
}
```

#### 4. Nginx reverse proxy

Три server блока:
- **Порт 80**: heartbeat endpoint + ACME challenge + редирект на 443
- **Порт 443**: HTTPS + Basic Auth, прокси на FastAPI:8586, исключение `/api/share/` из auth
- **Порт 8585**: HTTPS + Basic Auth, прокси на 127.0.0.1:8586

---

## 📋 ПОЛНЫЕ АЛГОРИТМЫ

### add_client() — пошагово

```python
def add_client(self, name: str) -> dict:
    """
    1. Валидация имени (только латиница, цифры, подчёркивание)
    2. Генерация ключей
    3. Выбор IP
    4. Чтение awg0.conf
    5. Добавление блока [Peer] в awg0.conf
    6. Запись awg0.conf
    7. Регистрация в ядре через awg set + tmpfile
    8. Генерация клиентского .conf
    9. Генерация SSH пароля
    10. Сохранение SSH credentials
    11. Возврат результата
    """

def _gen_keys(self):
    """Генерирует ключи через awg genkey и awg pubkey"""
    priv = subprocess.check_output(["awg", "genkey"]).decode().strip()
    pub = subprocess.check_output(
        ["awg", "pubkey"], input=priv.encode()
    ).decode().strip()
    return priv, pub

def _gen_psk(self):
    """Генерирует preshared key"""
    return subprocess.check_output(["awg", "genpsk"]).decode().strip()

def _next_ip(self) -> int:
    """Определяет следующий свободный IP в подсети 10.99.99.0/24"""
    # Ищем занятые IP через awg show dump
    try:
        dump = subprocess.check_output(
            ["awg", "show", self.nic, "dump"]
        ).decode()
        # Формат dump: interface, private, port, ...
        #            peer, preshared, endpoint, allowedips, ...
        used = set()
        for line in dump.splitlines():
            parts = line.strip().split()
            if len(parts) >= 5 and parts[4]:  # allowedips
                for ip in parts[4].split(","):
                    ip = ip.strip().split("/")[0]
                    if ip.startswith("10.99.99."):
                        used.add(int(ip.split(".")[3]))
    except:
        used = set()
    used.add(1)  # сервер
    used.add(0)  # broadcast

    for i in range(2, 255):
        if i not in used:
            return i
    raise Exception("No free IPs in subnet")

def _register_peer(self, pub, ps, ipv4, ipv6):
    """Регистрирует peer в ядре через временный файл"""
    # ВАЖНО: используем NamedTemporaryFile, а НЕ process substitution
    with tempfile.NamedTemporaryFile(mode='w', delete=False) as f:
        f.write(ps)
        tmpfile = f.name
    try:
        subprocess.run([
            "awg", "set", self.nic,
            "peer", pub,
            "preshared-key", tmpfile,
            "allowed-ips", f"{ipv4}/32,{ipv6}/128",
        ], check=True)
    finally:
        os.unlink(tmpfile)

def _unregister_peer(self, pub):
    """Удаляет peer из ядра"""
    subprocess.run([
        "awg", "set", self.nic,
        "peer", pub, "remove",
    ], check=True)
```

### revoke_client() — пошагово

```python
def revoke_client(self, name: str) -> dict:
    """
    1. Ищем блок [Peer] с # Name = {name} в awg0.conf
    2. Если не нашли — возвращаем ошибку
    3. Извлекаем PublicKey из найденного блока
    4. awg set ... peer ... remove
    5. Удаляем блок из конфига
    6. Сохраняем обновлённый конфиг
    7. Удаляем /opt/awg-web/clients/{name}.conf
    8. Удаляем /opt/awg-web/agents/{name}.exe (если есть)
    9. Удаляем /opt/awg-web/agents/ssh_{name}.json (если есть)
    10. Возвращаем {"status": "ok", "peer_removed": pubkey}
    """
```

**Формат awg0.conf (парсинг INI-секций):**

```ini
[Interface]
PrivateKey = ...
Address = 10.99.99.1/24
ListenPort = 53602
Jc = 10
Jmin = 50
Jmax = 1000
S1 = 26
S2 = 45
S3 = 129
S4 = 21
H1 = 189274651-189274651
H2 = 189274651-189274651
H3 = 189274651-189274651
H4 = 189274651-189274651
I1 = <b ...
I2 = <i ...
I3 = <i ...
I4 = <i ...
I5 = <i ...

# Name = client01
[Peer]
PublicKey = ...
PresharedKey = ...
AllowedIPs = 10.99.99.2/32, fd42:42:42::2/128
```

Каждый блок `[Peer]` отделён от других пустой строкой. Комментарий `# Name = ...` предшествует `[Peer]`.

**Парсинг:**
```python
def _parse_conf_blocks(self):
    content = open(f"/etc/amnezia/amneziawg/{self.nic}.conf").read()
    blocks = content.strip().split("\n\n")
    # first block — [Interface]
    peers = blocks[1:]  # остальные — [Peer]
    return peers

def _rebuild_conf(self, interface_block, peer_blocks):
    return interface_block.strip() + "\n\n" + "\n\n".join(peer_blocks)
```

### build_agent() — пошагово

```python
def build_agent(name, extra_env=None):
    """
    1. Копируем agent_tmpl → agent_src/{name}
    2. Читаем /opt/awg-web/clients/{name}.conf
    3. Парсим конфиг (секции [Interface] и [Peer])
    4. Извлекаем: private_key, address, dns, jc, jmin, ..., server_pub, preshared
    5. Генерируем SSH пароль (16 байт token_urlsafe)
    6. Заменяем плейсхолдеры в main.go
    7. Встраиваем wintun.dll (base64)
    8. Перезаписываем go.mod с amneziawg-go v0.2.19
    9. go mod tidy + go mod download
    10. GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -ldflags="-s -w"
    11. Сохраняем .exe в /opt/awg-web/agents/{name}.exe
    12. Сохраняем SSH credentials в /opt/awg-web/agents/ssh_{name}.json
    13. Очищаем agent_src/{name}
    14. Возвращаем путь к .exe
    """
```

**Плейсхолдеры в main.go:**

```go
var clientName = "CLIENT_NAME_PLACEHOLDER"
var serverIP = "SERVER_PUB_IP_PLACEHOLDER"
var serverPort = SERVER_PORT_PLACEHOLDER
var privateKey = "PRIVATE_KEY_PLACEHOLDER"
var presharedKey = "PRESHARED_KEY_PLACEHOLDER"
var address = "ADDRESS_PLACEHOLDER"
var addressV6 = "ADDRESS_V6_PLACEHOLDER"
var dns = "DNS_PLACEHOLDER"
var sshUsername = "SSH_USERNAME_PLACEHOLDER"
var sshPassword = "SSH_PASSWORD_PLACEHOLDER"
var serverPubKey = "SERVER_PUB_KEY_PLACEHOLDER"

// AWG 2.0 (hex)
var jc = "JC_PLACEHOLDER"
var jmin = "JMIN_PLACEHOLDER"
var jmax = "JMAX_PLACEHOLDER"
var s1 = "S1_PLACEHOLDER"
var s2 = "S2_PLACEHOLDER"
var s3 = "S3_PLACEHOLDER"
var s4 = "S4_PLACEHOLDER"
var h1 = "H1_PLACEHOLDER"
var h2 = "H2_PLACEHOLDER"
var h3 = "H3_PLACEHOLDER"
var h4 = "H4_PLACEHOLDER"
var i1 = "I1_PLACEHOLDER"
var i2 = "I2_PLACEHOLDER"
var i3 = "I3_PLACEHOLDER"
var i4 = "I4_PLACEHOLDER"
var i5 = "I5_PLACEHOLDER"
```

**go.mod (принудительно):**

```go
module agent

go 1.23

require (
    github.com/amnezia-vpn/amneziawg-go v0.2.19
    golang.org/x/crypto v0.28.0
    golang.org/x/sys v0.26.0
)

require (
    github.com/google/btree v1.1.3 // indirect
    golang.org/x/net v0.30.0 // indirect
)
```

---

## 🔌 UAPI В АГЕНТЕ (ДЕТАЛИ)

### Подключение

```go
import (
    "github.com/amnezia-vpn/amneziawg-go/uapi"
)

func uapiConnect() (*uapi.Conn, error) {
    // Named pipe Windows
    pipePath := `\\.\pipe\ProtectedPrefix\Nsi\AmneziaWG\awg0`
    conn, err := uapi.Dial(pipePath)
    if err != nil {
        return nil, err
    }
    return conn, nil
}
```

### Установка конфига

```go
func uapiSetConfig(conn *uapi.Conn, cfg clientConfig) error {
    // Interface config
    setCmd := fmt.Sprintf(`set=0
private_key=%s
listen_port=%d
jc=%s
jmin=%s
jmax=%s
s1=%s
s2=%s
s3=%s
s4=%s
h1=%s
h2=%s
h3=%s
h4=%s
i1=%s
i2=%s
i3=%s
i4=%s
i5=%s
`,
        b64ToHex(cfg.PrivateKey),
        cfg.ListenPort,
        b64ToHex(cfg.Jc), b64ToHex(cfg.Jmin), b64ToHex(cfg.Jmax),
        b64ToHex(cfg.S1), b64ToHex(cfg.S2),
        b64ToHex(cfg.S3), b64ToHex(cfg.S4),
        b64ToHex(cfg.H1), b64ToHex(cfg.H2),
        b64ToHex(cfg.H3), b64ToHex(cfg.H4),
        b64ToHex(cfg.I1), b64ToHex(cfg.I2),
        b64ToHex(cfg.I3), b64ToHex(cfg.I4), b64ToHex(cfg.I5),
    )
    _, err := conn.Write([]byte(setCmd))
    if err != nil {
        return fmt.Errorf("write config: %w", err)
    }

    // Peer config
    peerCmd := fmt.Sprintf(`set=0
public_key=%s
preshared_key=%s
allowed_ip=%s
endpoint=%s:%d
persistent_keepalive_interval=25
`,
        b64ToHex(cfg.ServerPubKey),
        b64ToHex(cfg.PresharedKey),
        cfg.AllowedIPs,
        cfg.ServerIP, cfg.ServerPort,
    )
    _, err = conn.Write([]byte(peerCmd))
    if err != nil {
        return fmt.Errorf("write peer: %w", err)
    }

    return nil
}
```

### b64ToHex

```go
func b64ToHex(s string) string {
    decoded, err := base64.StdEncoding.DecodeString(s)
    if err != nil {
        return s // fallback: вернуть как есть
    }
    return hex.EncodeToString(decoded)
}
```

**Зачем hex?** UAPI в AmneziaWG ожидает hex-формат для бинарных полей (ключи, junk параметры, init пакеты). WireGuard использует base64, но AmneziaWG изменил протокол UAPI.

---

## 🔑 SSH-СЕРВЕР В АГЕНТЕ (ДЕТАЛИ)

### Полный код

```go
func startSSH() {
    config := &ssh.ServerConfig{
        PasswordCallback: func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
            if c.User() == sshUsername && string(pass) == sshPassword {
                return nil, nil
            }
            return nil, fmt.Errorf("password rejected for %s", c.User())
        },
        // Не используем PublicKeyCallback
        ServerVersion: "SSH-2.0-OpenSSH_for_Windows_8.1",
    }

    privateBytes := generateSSHHostKey() // генерируем или используем фиксированный key
    private, err := ssh.ParsePrivateKey(privateBytes)
    if err != nil {
        log.Fatalf("Failed to parse private key: %v", err)
    }
    config.AddHostKey(private)

    // Bind retry: 20 попыток по 500мс
    var listener net.Listener
    for i := 0; i < 20; i++ {
        listener, err = net.Listen("tcp", ":22")
        if err == nil {
            break
        }
        log.Printf("SSH bind attempt %d failed: %v", i+1, err)
        time.Sleep(500 * time.Millisecond)
    }
    if listener == nil {
        log.Fatalf("Failed to bind SSH after 20 attempts")
    }
    log.Printf("SSH server listening on :22")

    for {
        conn, err := listener.Accept()
        if err != nil {
            log.Printf("SSH accept error: %v", err)
            continue
        }
        go handleSSHConnection(conn, config)
    }
}

func handleSSHConnection(conn net.Conn, config *ssh.ServerConfig) {
    srv, chans, reqs, err := ssh.NewServerConn(conn, config)
    if err != nil {
        log.Printf("SSH handshake failed: %v", err)
        return
    }
    defer srv.Close()

    go ssh.DiscardRequests(reqs)

    for newChannel := range chans {
        if newChannel.ChannelType() != "session" {
            newChannel.Reject(ssh.UnknownChannelType, "unknown channel type")
            continue
        }

        channel, requests, err := newChannel.Accept()
        if err != nil {
            log.Printf("Could not accept channel: %v", err)
            continue
        }

        go func() {
            defer channel.Close()
            for req := range requests {
                switch req.Type {
                case "exec":
                    handleExec(channel, req)
                case "shell":
                    handleShell(channel, req)
                case "pty-req":
                    req.Reply(true, nil)
                default:
                    req.Reply(false, nil)
                }
            }
        }()
    }
}
```

### Обработка exec

```go
func handleExec(channel ssh.Channel, req *ssh.Request) {
    var payload struct {
        Command string
    }
    if err := ssh.Unmarshal(req.Payload, &payload); err != nil {
        log.Printf("Failed to unmarshal exec payload: %v", err)
        req.Reply(false, nil)
        return
    }
    req.Reply(true, nil)

    log.Printf("Executing: %s", payload.Command)

    // ВАЖНО: команда идёт через cmd.exe /C
    cmd := exec.Command("cmd.exe", "/C", payload.Command)

    var stdout, stderr bytes.Buffer
    cmd.Stdout = &stdout
    cmd.Stderr = &stderr

    err := cmd.Run()

    if err != nil {
        stderr.WriteString(err.Error())
    }

    // Отправляем код возврата
    exitStatus := 0
    if err != nil {
        if exitErr, ok := err.(*exec.ExitError); ok {
            exitStatus = exitErr.ExitCode()
        } else {
            exitStatus = 1
        }
    }

    channel.Write(stdout.Bytes())
    channel.Stderr().Write(stderr.Bytes())
    channel.SendRequest("exit-status", false,
        ssh.Marshal(struct{ ExitStatus uint32 }{uint32(exitStatus)}))
}
```

### Обработка shell (hex-формат для вывода)

```go
func handleShell(channel ssh.Channel, req *ssh.Request) {
    req.Reply(true, nil)

    // Создаём cmd.exe для интерактивной сессии
    cmd := exec.Command("cmd.exe")
    cmd.Stdin = channel
    cmd.Stdout = channel
    cmd.Stderr = channel.Stderr()

    // Устанавливаем кодировку 65001 (UTF-8) для корректного вывода
    cmd.Env = append(os.Environ(), "CHCP=65001")

    cmd.Run()
    channel.Close()
}
```

---

## 🖨 ПЕЧАТЬ (ПОЛНЫЙ РАЗБОР ПРОБЛЕМЫ)

### Почему не работает простой способ

```powershell
# ПРОБЛЕМА 1: Пайп ломается
ssh.exec_command("cmd /c echo test | Out-Printer 'Name'")
# Go transform: cmd.exe /C "cmd /c echo test | Out-Printer 'Name'"
# cmd.exe видит: "cmd /c echo test | Out-Printer 'Name'" (с кавычками)
# Кавычки ломают интерпретацию |

# ПРОБЛЕМА 2: Кодировка
ssh.exec_command("cmd /c echo Привет > file.txt")
# cmd.exe выдаёт в CP866
# Out-Printer ожидает Windows-1251
# → кракозябры
```

### Решение: PowerShell -EncodedCommand

```python
import base64

def print_via_ssh(ssh, printer_name, text):
    """
    Печать текста на принтер Windows через SSH агента.
    Использует PowerShell -EncodedCommand для обхода проблем с пайпами.
    """
    ps_script = f'''
$text = @"
{text}
"@
$file = "$env:TEMP\\print_{uuid4().hex}.txt"
[IO.File]::WriteAllText($file, $text, [Text.Encoding]::UTF8)
Get-Content $file -Encoding UTF8 | Out-Printer -Name "{printer_name}"
Remove-Item $file
'''
    # Кодируем в UTF-16LE (PowerShell ожидает именно так)
    encoded = base64.b64encode(ps_script.encode("utf-16le")).decode()
    cmd = f"powershell -NoProfile -NonInteractive -EncodedCommand {encoded}"

    stdin, stdout, stderr = ssh.exec_command(cmd)
    out = stdout.read().decode("utf-8", errors="replace")
    err = stderr.read().decode("utf-8", errors="replace")

    if err:
        log.warning(f"Print stderr: {err}")

    return out
```

### Известные принтеры на клиенте

```python
PRINTERS = [
    "Продажи-стол 2",
    "Продажи стол 01",
    "Продажи 2 стол",
    "Продажи - 02",
    # Все — Canon Generic Plus UFR II V240
]
```

### Проверка принтеров через SSH

```powershell
# Список принтеров
Get-Printer | Select-Object Name, DriverName, PortName

# Проверка конкретного принтера
Get-Printer -Name "Продажи-стол 2" | Format-List
```

---

## 📸 СКРИНШОТ (ПОЛНЫЙ РАЗБОР)

### PowerShell на клиенте

```powershell
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# Захват экрана
$bounds = [Windows.Forms.Screen]::PrimaryScreen.Bounds
$bitmap = New-Object Drawing.Bitmap $bounds.Width, $bounds.Height
$graphics = [Drawing.Graphics]::FromImage($bitmap)
$graphics.CopyFromScreen($bounds.X, $bounds.Y, 0, 0, $bounds.Size)

# Конвертация в PNG → base64
$stream = New-Object IO.MemoryStream
$bitmap.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
$bytes = $stream.ToArray()
$stream.Close()
$graphics.Dispose()
$bitmap.Dispose()

# Выводим ТОЛЬКО base64 строку (никакого мусора)
[Convert]::ToBase64String($bytes)
```

### Python на сервере

```python
import re
import base64

def take_screenshot(ssh, client_name):
    ps_script = """
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$bounds = [Windows.Forms.Screen]::PrimaryScreen.Bounds
$bitmap = New-Object Drawing.Bitmap $bounds.Width, $bounds.Height
$graphics = [Drawing.Graphics]::FromImage($bitmap)
$graphics.CopyFromScreen($bounds.X, $bounds.Y, 0, 0, $bounds.Size)
$stream = New-Object IO.MemoryStream
$bitmap.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
[Convert]::ToBase64String($stream.ToArray())
"""

    # PowerShell -EncodedCommand
    encoded = base64.b64encode(ps_script.encode("utf-16le")).decode()
    cmd = f"powershell -NoProfile -NonInteractive -EncodedCommand {encoded}"

    stdin, stdout, stderr = ssh.exec_command(cmd)
    output = stdout.read().decode("utf-8", errors="replace")

    # Извлекаем PNG base64
    # PNG base64 всегда начинается с iVBOR
    match = re.search(r'(iVBOR[A-Za-z0-9+/=]+)', output)
    if not match:
        err = stderr.read().decode("utf-8", errors="replace")
        raise Exception(f"Screenshot failed: {err}")

    # Декодируем и сохраняем
    png_data = base64.b64decode(match.group(1))
    save_path = f"/opt/awg-web/agents/desktop_{client_name}.png"
    with open(save_path, "wb") as f:
        f.write(png_data)

    log.info(f"Screenshot saved: {save_path} ({len(png_data)} bytes)")

    # Создаём временную ссылку
    share_resp = requests.post(
        f"http://localhost:8586/api/share?file={save_path}"
    )
    share_data = share_resp.json()

    return {
        "file": save_path,
        "size": len(png_data),
        "share_url": share_data["url"],
        "expires_in": share_data["expires_in"],
    }
```

---

## 🔗 SHARE ENDPOINT (ПОЛНЫЙ КОД)

### main.py — share

```python
import secrets
import time
import threading
import os
from fastapi import HTTPException
from fastapi.responses import FileResponse

# In-memory хранилище: {token: (filepath, expires_at)}
shared_files = {}
shared_files_lock = threading.Lock()

def start_cleanup_thread():
    """Запускает фоновый тред для очистки просроченных файлов"""
    def cleanup():
        while True:
            time.sleep(30)
            now = time.time()
            with shared_files_lock:
                expired = []
                for token, (path, exp) in shared_files.items():
                    if now > exp:
                        expired.append(token)
                for token in expired:
                    filepath, _ = shared_files.pop(token)
                    try:
                        if os.path.exists(filepath):
                            os.remove(filepath)
                            log.info(f"Cleaned up expired shared file: {filepath}")
                    except Exception as e:
                        log.error(f"Cleanup error: {e}")

    thread = threading.Thread(target=cleanup, daemon=True)
    thread.start()


@app.on_event("startup")
async def startup():
    start_cleanup_thread()


@app.post("/api/share")
async def share_file(file: str):
    """Создаёт временную ссылку на файл (4 минуты)"""
    if not os.path.exists(file):
        raise HTTPException(status_code=404, detail="File not found")

    token = secrets.token_urlsafe(24)  # 32 символа, высокоэнтропийный
    expires_at = time.time() + 240     # 4 минуты

    with shared_files_lock:
        shared_files[token] = (file, expires_at)

    return {
        "url": f"/api/share/{token}",
        "token": token,
        "expires_in": 240,
        "file": os.path.basename(file),
    }


@app.get("/api/share/{token}")
async def get_shared_file(token: str):
    """Отдаёт файл по временной ссылке"""
    with shared_files_lock:
        data = shared_files.get(token)

    if not data:
        raise HTTPException(status_code=404, detail="Link expired or invalid")

    filepath, expires_at = data

    if time.time() > expires_at:
        with shared_files_lock:
            shared_files.pop(token, None)
        try:
            if os.path.exists(filepath):
                os.remove(filepath)
        except:
            pass
        raise HTTPException(status_code=404, detail="Link expired")

    return FileResponse(
        filepath,
        media_type="application/octet-stream",
        filename=os.path.basename(filepath),
    )
```

---

## 📄 ВЕБ-ИНТЕРФЕЙС (index.html — СТРУКТУРА)

### HTML структура

```html
<!DOCTYPE html>
<html>
<head>
    <title>AWG Panel</title>
    <!-- Стили: простой CSS (светлая тема, таблицы, кнопки) -->
    <style>
        body { font-family: monospace; background: #f5f5f5; }
        table { border-collapse: collapse; width: 100%; background: white; }
        th, td { border: 1px solid #ddd; padding: 8px; text-align: left; }
        th { background: #333; color: white; }
        .btn { padding: 5px 10px; cursor: pointer; border: 1px solid #999; }
        .modal { display: none; position: fixed; top: 50%; left: 50%; ... }
        .status-online { color: green; }
        .status-offline { color: red; }
    </style>
</head>
<body>
    <h1>AWG VPN Panel</h1>

    <!-- Server Info -->
    <h2>Server</h2>
    <table id="server-table">
        <tr><th>Interface</th><td>awg0</td></tr>
        <tr><th>Public Key</th><td id="server-pubkey">...</td></tr>
        <tr><th>Listen Port</th><td id="server-port">53602</td></tr>
        <tr><th>Subnet</th><td>10.99.99.0/24, fd42:42:42::/64</td></tr>
        <tr><th>Endpoint</th><td id="server-endpoint">198.51.100.1:53602</td></tr>
    </table>

    <!-- Clients -->
    <h2>Clients</h2>
    <form id="add-client-form">
        <input type="text" id="client-name" placeholder="Client name" required>
        <button type="submit">+ Add Client</button>
    </form>
    <table id="clients-table">
        <thead>
            <tr><th>Name</th><th>IPv4</th><th>IPv6</th><th>Config</th><th>Agent</th><th>Actions</th></tr>
        </thead>
        <tbody id="clients-tbody"></tbody>
    </table>

    <!-- Agents -->
    <h2>Agents</h2>
    <table id="agents-table">
        <thead>
            <tr><th>Name</th><th>IP</th><th>Status</th><th>Actions</th></tr>
        </thead>
        <tbody id="agents-tbody"></tbody>
    </table>

    <!-- Модальные окна -->
    <div id="config-modal" class="modal">
        <pre id="config-text"></pre>
    </div>
    <div id="qr-modal" class="modal">
        <img id="qr-image" src="">
    </div>
    <div id="ssh-modal" class="modal">
        <pre id="ssh-text"></pre>
    </div>

    <script>
        // JavaScript (смотри ниже)
    </script>
</body>
</html>
```

### JavaScript логика

```javascript
// Auto-refresh каждые 10 секунд
async function refreshStatus() {
    try {
        const resp = await fetch('/api/status');
        const data = await resp.json();
        updateServerTable(data.server);
        updateClientsTable(data.clients);
    } catch(e) {
        console.error('Status refresh failed:', e);
    }
}

async function refreshAgents() {
    try {
        const resp = await fetch('/api/agents');
        const data = await resp.json();
        updateAgentsTable(data.agents);
    } catch(e) {
        console.error('Agents refresh failed:', e);
    }
}

// Auto-refresh
setInterval(refreshStatus, 10000);
setInterval(refreshAgents, 10000);
refreshStatus();
refreshAgents();

// Add client
document.getElementById('add-client-form').onsubmit = async (e) => {
    e.preventDefault();
    const name = document.getElementById('client-name').value;
    const resp = await fetch('/api/clients', {
        method: 'POST',
        headers: {'Content-Type': 'application/json'},
        body: JSON.stringify({name}),
    });
    if (resp.ok) {
        document.getElementById('client-name').value = '';
        refreshStatus();
    } else {
        alert('Failed to create client');
    }
};

// Actions
async function showConfig(name) { ... }
async function downloadConfig(name) { ... }
async function showQR(name) { ... }
async function buildAgent(name) { ... }
async function downloadAgent(name) { ... }
async function showSSH(name) { ... }
async function deleteClient(name) { ... }
async function deleteAgent(name) { ... }
```

---

## 🌐 NGINX КОНФИГ (ПОЛНЫЙ)

```nginx
# /etc/nginx/sites-enabled/default

# ====== Порт 80 ======
server {
    listen 80;
    server_name vpn.example.com;

    # Heartbeat endpoint (без auth, прокси на FastAPI)
    location /api/agents/heartbeat {
        proxy_pass http://127.0.0.1:8586;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    # ACME challenge для Let's Encrypt
    location ~ /.well-known/acme-challenge {
        root /var/www/html;
    }

    # Всё остальное → редирект на HTTPS (кроме heartbeat)
    location / {
        return 301 https://$host$request_uri;
    }
}

# ====== Порт 443 (HTTPS) ======
server {
    listen 443 ssl http2;
    server_name vpn.example.com;

    # Let's Encrypt сертификаты
    ssl_certificate /etc/letsencrypt/live/vpn.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/vpn.example.com/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;

    # Basic Auth для всей панели
    auth_basic "AWG Panel";
    auth_basic_user_file /etc/nginx/.htpasswd;

    # Share endpoint — без Basic Auth!
    location /api/share/ {
        auth_basic off;
        proxy_pass http://127.0.0.1:8586;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    # Статические файлы агентов (скачивание .exe)
    location /agents/ {
        alias /opt/awg-web/agents/;
    }

    # Основной прокси на FastAPI
    location / {
        proxy_pass http://127.0.0.1:8586;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_read_timeout 90s;
        proxy_connect_timeout 90s;
        proxy_send_timeout 90s;

        # Для long-polling heartbeat
        proxy_buffering off;
    }
}

# ====== Порт 8585 — HTTPS + Basic Auth, прокси на 127.0.0.1:8586 ======
server {
    listen 8585 ssl http2;
    server_name vpn.example.com;

    ssl_certificate /etc/letsencrypt/live/vpn.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/vpn.example.com/privkey.pem;

    auth_basic "Restricted";
    auth_basic_user_file /etc/nginx/.htpasswd;

    location / {
        proxy_pass http://127.0.0.1:8586;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
```

### Создание .htpasswd

```bash
# Логин: ADMIN, пароль: sTr0nG!pAsS#9
htpasswd -c /etc/nginx/.htpasswd ADMIN
# Вводим пароль
```

---

## ⚙️ SYSTEMD СЕРВИС

```ini
# /etc/systemd/system/awg-web.service
[Unit]
Description=AmneziaWG Web Panel
After=network.target amneziawg.service
Wants=amneziawg.service

[Service]
Type=simple
User=root
WorkingDirectory=/opt/awg-web
ExecStart=/opt/awg-web/.venv/bin/uvicorn main:app \
    --host 127.0.0.1 \
    --port 8586 \
    --log-level info \
    --timeout-keep-alive 75
Restart=on-failure
RestartSec=5
Environment=PYTHONUNBUFFERED=1
Environment=PYTHONPATH=/opt/awg-web

# Логи
StandardOutput=append:/opt/awg-web/awg-web.log
StandardError=append:/opt/awg-web/awg-web.log

[Install]
WantedBy=multi-user.target
```

---

## 🚀 DEPLOY.SH — ПОЛНАЯ ЛОГИКА

```bash
#!/bin/bash
set -e

echo "=== AmneziaWG Full Stack Deployment ==="
echo ""

# === Ввод параметров (идентично amneziawg_v2.0-install-SRC) ===
# Detect public IP
SERVER_PUB_IP=$(curl -s ifconfig.me)
if [[ -z ${SERVER_PUB_IP} ]]; then
    SERVER_PUB_IP=$(curl -s ipv6.icanhazip.com)
fi
read -rp "Public IPv4 or IPv6 address or domain: " -e -i "${SERVER_PUB_IP}" SERVER_PUB_IP

# Detect public interface and pre-fill for the user
SERVER_NIC="$(ip -4 route ls | grep default | grep -Po '(?<=dev )(\S+)' | head -1)"
until [[ ${SERVER_PUB_NIC} =~ ^[a-zA-Z0-9_]+$ ]]; do
read -rp "Public interface: " -e -i "${SERVER_NIC}" SERVER_PUB_NIC
done

until [[ ${SERVER_AWG_NIC} =~ ^[a-zA-Z0-9_]+$ && ${#SERVER_AWG_NIC} -lt 16 ]]; do
read -rp "AmneziaWG interface name: " -e -i awg0 SERVER_AWG_NIC
done

until [[ ${SERVER_AWG_IPV4} =~ ^([0-9]{1,3}\.){3} ]]; do
read -rp "Server AmneziaWG IPv4: " -e -i 10.66.66.1 SERVER_AWG_IPV4
done

until [[ ${SERVER_AWG_IPV6} =~ ^([a-f0-9]{1,4}:){3,4}: ]]; do
read -rp "Server AmneziaWG IPv6: " -e -i fd42:42:42::1 SERVER_AWG_IPV6
done

# Generate random number within private ports range
RANDOM_PORT=$(shuf -i49152-65535 -n1)
until [[ ${SERVER_PORT} =~ ^[0-9]+$ ]] && [ "${SERVER_PORT}" -ge 1 ] && [ "${SERVER_PORT}" -le 65535 ]; do
read -rp "Server AmneziaWG port [1-65535]: " -e -i "${RANDOM_PORT}" SERVER_PORT
done

# Adguard DNS by default
until [[ ${CLIENT_DNS_1} =~ ^((25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)$ ]]; do
read -rp "First DNS resolver to use for the clients: " -e -i 1.1.1.1 CLIENT_DNS_1
done
until [[ ${CLIENT_DNS_2} =~ ^((25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)$ ]]; do
read -rp "Second DNS resolver to use for the clients (optional): " -e -i 1.0.0.1 CLIENT_DNS_2
if [[ ${CLIENT_DNS_2} == "" ]]; then
    CLIENT_DNS_2="${CLIENT_DNS_1}"
fi
done

until [[ ${ALLOWED_IPS} =~ ^.+$ ]]; do
echo -e "\nAmneziaWG uses a parameter called AllowedIPs to determine what is routed over the VPN."
read -rp "Allowed IPs list for generated clients (leave default to route everything): " -e -i '0.0.0.0/0,::/0' ALLOWED_IPS
if [[ ${ALLOWED_IPS} == "" ]]; then
    ALLOWED_IPS="0.0.0.0/0,::/0"
fi
done

# Keepalive interval
until [[ ${KEEPALIVE} =~ ^[0-9]+$ ]] && [ "${KEEPALIVE}" -ge 0 ] && [ "${KEEPALIVE}" -le 65535 ]; do
read -rp "Keepalive interval [0-65535]: " -e -i 15 KEEPALIVE
done

# Jc
RANDOM_AWG_JC=$(shuf -i3-10 -n1)
until [[ ${SERVER_AWG_JC} =~ ^[0-9]+$ ]] && (( ${SERVER_AWG_JC} >= 1 )) && (( ${SERVER_AWG_JC} <= 128 )); do
read -rp "Server AmneziaWG Jc [1-128]: " -e -i "${RANDOM_AWG_JC}" SERVER_AWG_JC
done

# Jmin
until [[ ${SERVER_AWG_JMIN} =~ ^[0-9]+$ ]] && (( ${SERVER_AWG_JMIN} >= 1 )) && (( ${SERVER_AWG_JMIN} <= 1280 )); do
read -rp "Server AmneziaWG Jmin [1-1280]: " -e -i 50 SERVER_AWG_JMIN
done

# Jmax
until [[ ${SERVER_AWG_JMAX} =~ ^[0-9]+$ ]] && (( ${SERVER_AWG_JMAX} >= 1 )) && (( ${SERVER_AWG_JMAX} <= 1280 )); do
read -rp "Server AmneziaWG Jmax [1-1280]: " -e -i 1000 SERVER_AWG_JMAX
done

# S1-S4
RANDOM_AWG_S1=$(shuf -i15-150 -n1)
RANDOM_AWG_S2=$(shuf -i15-150 -n1)
RANDOM_AWG_S3=$(shuf -i15-150 -n1)
RANDOM_AWG_S4=$(shuf -i15-150 -n1)
until [[ ${SERVER_AWG_S1} =~ ^[0-9]+$ ]] && (( ${SERVER_AWG_S1} >= 15 )) && (( ${SERVER_AWG_S1} <= 150 )); do
read -rp "Server AmneziaWG S1 [15-150]: " -e -i "${RANDOM_AWG_S1}" SERVER_AWG_S1
done
until [[ ${SERVER_AWG_S2} =~ ^[0-9]+$ ]] && (( ${SERVER_AWG_S2} >= 15 )) && (( ${SERVER_AWG_S2} <= 150 )); do
read -rp "Server AmneziaWG S2 [15-150]: " -e -i "${RANDOM_AWG_S2}" SERVER_AWG_S2
done
until [[ ${SERVER_AWG_S3} =~ ^[0-9]+$ ]] && (( ${SERVER_AWG_S3} >= 15 )) && (( ${SERVER_AWG_S3} <= 150 )); do
read -rp "Server AmneziaWG S3 [15-150]: " -e -i "${RANDOM_AWG_S3}" SERVER_AWG_S3
done
until [[ ${SERVER_AWG_S4} =~ ^[0-9]+$ ]] && (( ${SERVER_AWG_S4} >= 15 )) && (( ${SERVER_AWG_S4} <= 150 )); do
read -rp "Server AmneziaWG S4 [15-150]: " -e -i "${RANDOM_AWG_S4}" SERVER_AWG_S4
done

# I1-I5
read -rp "I1 [default: <b 0x0844...>]: " SERVER_AWG_I1
read -rp "I2 (optional, press Enter to skip): " SERVER_AWG_I2
read -rp "I3 (optional, press Enter to skip): " SERVER_AWG_I3
read -rp "I4 (optional, press Enter to skip): " SERVER_AWG_I4
read -rp "I5 (optional, press Enter to skip): " SERVER_AWG_I5

# Web panel settings
read -rp "Domain (for Let's Encrypt, or empty for self-signed): " DOMAIN
read -rp "Web panel username [admin]: " -e -i admin WEB_USER
read -s -p "Web panel password: " WEB_PASS
echo ""

# Map to internal vars used later
SERVER_IP="${SERVER_PUB_IP}"
AWG_PORT="${SERVER_PORT}"
IPV4_SUBNET="${SERVER_AWG_IPV4%.*}.0/24"
IPV6_SUBNET="${SERVER_AWG_IPV6%:*}::/64"
DNS1="${CLIENT_DNS_1}"
DNS2="${CLIENT_DNS_2}"
JC="${SERVER_AWG_JC}"
JMIN="${SERVER_AWG_JMIN}"
JMAX="${SERVER_AWG_JMAX}"
S1="${SERVER_AWG_S1}"
S2="${SERVER_AWG_S2}"
S3="${SERVER_AWG_S3}"
S4="${SERVER_AWG_S4}"
I1="${SERVER_AWG_I1}"
I2="${SERVER_AWG_I2}"
I3="${SERVER_AWG_I3}"
I4="${SERVER_AWG_I4}"
I5="${SERVER_AWG_I5}"

# === Установка пакетов ===
apt update
apt install -y make gcc net-tools resolvconf git python3 python3-pip dkms \
    python3-venv nginx certbot qrencode


# === Установка Go ===
wget -q "https://go.dev/dl/go1.24.4.linux-amd64.tar.gz"
tar -C /usr/local -xzf go1.24.4.linux-amd64.tar.gz
export PATH=$PATH:/usr/local/go/bin
# === Сборка AmneziaWG из исходников ===
echo ">>> Установка заголовков ядра..."
KERNEL_VER=$(uname -r)
apt install -y linux-headers-${KERNEL_VER}

echo ">>> Клонирование amneziawg-linux-kernel-module..."
mkdir -p ~/awg-src
cd ~/awg-src
git clone --depth 1 https://github.com/amnezia-vpn/amneziawg-linux-kernel-module.git

cd ~/awg-src/amneziawg-linux-kernel-module/src
make dkms-install
dkms add -m amneziawg -v 1.0.0
dkms build -m amneziawg -v 1.0.0
dkms install -m amneziawg -v 1.0.0

echo ">>> Сборка amneziawg-tools..."
cd ~/awg-src
git clone --depth 1 https://github.com/amnezia-vpn/amneziawg-tools.git
cd amneziawg-tools/src
make
make install
cd ~


# === Sysctl ===
cat >> /etc/sysctl.conf <<EOF
net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1
net.ipv4.conf.all.proxy_arp=1
EOF
sysctl -p

# === Создание AWG интерфейса ===
ip link add dev ${SERVER_AWG_NIC} type awg
ip addr add ${SERVER_AWG_IPV4%.*}.1/24 dev ${SERVER_AWG_NIC}
ip addr add ${SERVER_AWG_IPV6%:*}::1/64 dev ${SERVER_AWG_NIC}
ip link set ${SERVER_AWG_NIC} up

# === Настройка AWG ===
awg genkey | tee /etc/amnezia/amneziawg/privatekey | awg pubkey > /etc/amnezia/amneziawg/publickey
awg set ${SERVER_AWG_NIC} private-key /etc/amnezia/amneziawg/privatekey
awg set ${SERVER_AWG_NIC} listen-port ${SERVER_PORT}
awg set ${SERVER_AWG_NIC} jc ${SERVER_AWG_JC}
awg set ${SERVER_AWG_NIC} jmin ${SERVER_AWG_JMIN}
awg set ${SERVER_AWG_NIC} jmax ${SERVER_AWG_JMAX}
awg set ${SERVER_AWG_NIC} s1 ${SERVER_AWG_S1}
awg set ${SERVER_AWG_NIC} s2 ${SERVER_AWG_S2}
awg set ${SERVER_AWG_NIC} s3 ${SERVER_AWG_S3}
awg set ${SERVER_AWG_NIC} s4 ${SERVER_AWG_S4}
[ -n "${SERVER_AWG_I1}" ] && awg set ${SERVER_AWG_NIC} i1 ${SERVER_AWG_I1}
[ -n "${SERVER_AWG_I2}" ] && awg set ${SERVER_AWG_NIC} i2 ${SERVER_AWG_I2}
[ -n "${SERVER_AWG_I3}" ] && awg set ${SERVER_AWG_NIC} i3 ${SERVER_AWG_I3}
[ -n "${SERVER_AWG_I4}" ] && awg set ${SERVER_AWG_NIC} i4 ${SERVER_AWG_I4}
[ -n "${SERVER_AWG_I5}" ] && awg set ${SERVER_AWG_NIC} i5 ${SERVER_AWG_I5}

# === Сохранение params ===
cat > /etc/amnezia/amneziawg/params <<EOF
Jc=$JC
Jmin=$JMIN
Jmax=$JMAX
S1=$S1
S2=$S2
S3=$S3
S4=$S4
H1=$H1
H2=$H2
H3=$H3
H4=$H4
I1=$I1
I2=$I2
I3=$I3
I4=$I4
I5=$I5
EOF

# === Python venv ===
cd /opt/awg-web
python3 -m venv .venv
source .venv/bin/activate
pip install fastapi uvicorn python-multipart jinja2 paramiko aiofiles

# === Настройка nginx ===
# ... создание конфига из шаблона ...

# === Let's Encrypt (если домен указан) ===
if [ -n "$DOMAIN" ]; then
    certbot --nginx -d $DOMAIN --non-interactive --agree-tos -m admin@$DOMAIN
fi

# === Systemd сервис ===
systemctl daemon-reload
systemctl enable awg-web
systemctl start awg-web

echo ""
echo "=== Deployment complete ==="
echo "Web panel: https://$DOMAIN/"
echo "Username: $WEB_USER"
echo "Password: $WEB_PASS"
echo "AWG port: $AWG_PORT"
echo "Subnet: $IPV4_SUBNET, $IPV6_SUBNET"
```

---

## 🐛 ПОЛНЫЙ СПИСОК ПРОБЛЕМ И РЕШЕНИЙ (С ПРИМЕРАМИ)

### 1. Windows /32 route

**Симптом:** Агент запускается, но не может пинговать сервер через туннель.

**Диагностика:**
```bash
# На сервере — клиент есть?
awg show all dump | grep 10.99.99.2

# На клиенте (Windows) — есть ли маршрут?
route print -4 | findstr 10.66.66
# С /32: маршрута нет
# С /24: 10.66.66.0 255.255.255.0 On-link  10.66.66.x  1  awg0
```

**Решение:** Address = `10.66.66.x/24`, НЕ `/32`.

### 2. process substitution в sh

**Симптом:** `awg set` падает с ошибкой при использовании `<(echo ...)`.

**Причина:** `/bin/sh` на Ubuntu не поддерживает `<( )` (bashism).

**Ошибочный код:**
```bash
awg set awg0 peer $pub preshared-key <(echo $ps) allowed-ips $ip
# /bin/sh: Syntax error: "(" unexpected
```

**Правильный код (Python):**
```python
with tempfile.NamedTemporaryFile(mode='w', delete=False) as f:
    f.write(preshared_key)
    tmpfile = f.name
subprocess.run(["awg", "set", "awg0", "peer", pub, "preshared-key", tmpfile, ...])
os.unlink(tmpfile)
```

### 3. amneziawg-go v0.2.20+ ломает AWG 2.0

**Симптом:** UAPI set конфига не принимает S3, S4, I1.

**Причина:** В v0.2.20 изменили формат UAPI, убрали поддержку старых полей.

**Решение:** Пин на v0.2.19. В `build_agent.py` принудительно:

```python
go_mod_content = """
module agent
go 1.23
require github.com/amnezia-vpn/amneziawg-go v0.2.19
...
"""
with open(f"{agent_src}/go.mod", "w") as f:
    f.write(go_mod_content)
```

### 4. SSH bind до создания интерфейса

**Симптом:** Агент запущен, но SSH порт не открыт.

**Причина:** `net.Listen("tcp", ":22")` падает, т.к. TUN интерфейс ещё не получил IP.

**Решение:** Retry 20×500ms:

```go
var listener net.Listener
for i := 0; i < 20; i++ {
    listener, err = net.Listen("tcp", ":22")
    if err == nil {
        break
    }
    time.Sleep(500 * time.Millisecond)
}
```

### 5. qrencode без вывода

**Симптом:** QR-эндпоинт возвращает пустой ответ.

**Причина:** `qrencode -s 8 -t PNG` по умолчанию пишет в файл, не в stdout.

**Решение:** `qrencode -s 8 -t PNG -o -`. Флаг `-o -` обязателен для stdout.

### 6. Пайпы в SSH exec

**Симптом:** Команда с `|` возвращает ошибку или не работает.

**Механизм:** Go `exec.Command("cmd.exe", "/C", cmd)` → cmd.exe получает `"cmd.exe" /C "echo test | Out-Printer Name"`. Внешние кавычки от Go (`\"`) интерпретируются cmd.exe как часть команды.

**Решение:** PowerShell `-EncodedCommand`:
```python
ps = "echo test | Out-Printer 'Name'"
b64 = base64.b64encode(ps.encode("utf-16le")).decode()
ssh.exec_command(f"powershell -EncodedCommand {b64}")
```

### 7. Печать — кракозябры (CP866 vs 1251)

**Симптом:** Вместо русского текста — символы из другой кодировки.

**Причина:** `cmd /c echo Привет` → CP866. `Out-Printer` → Windows-1251.

**Решение:** Запись UTF-8 файла через PowerShell:
```powershell
[IO.File]::WriteAllText("$env:TEMP\file.txt", $text, [Text.Encoding]::UTF8)
Get-Content "$env:TEMP\file.txt" -Encoding UTF8 | Out-Printer -Name "Printer Name"
```

### 8. Мобильные приложения не открывают конфиг

**Симптом:** Конфиг с S3/S4/I1 не импортируется в мобильный AmneziaVPN.

**Решение:** Добавить параметр `?compat=true`:

```python
@app.get("/api/clients/{name}/config")
async def client_config(name: str, compat: bool = False):
    config_text = read_config(name)
    if compat:
        # Удаляем строки, несовместимые с мобильными клиентами
        lines = config_text.splitlines()
        lines = [l for l in lines if not any(
            l.strip().startswith(x) for x in ["S3", "S4", "I1", "I2", "I3", "I4", "I5"]
        )]
        config_text = "\n".join(lines)
    return Response(content=config_text, media_type="text/plain")
```

### 9. Регистрация через awg set — только runtime

**Симптом:** После перезапуска AWG интерфейса пиры пропадают.

**Причина:** `awg set` модифицирует только runtime-конфигурацию в ядре.

**Решение:** Всегда дублировать изменения в `/etc/amnezia/amneziawg/awg0.conf`.

### 10. Кросс-компиляция без CGO

**Симптом:** `go build` падает с ошибками про gcc/mingw.

**Причина:** `CGO_ENABLED=1` требует кросс-компилятор C для Windows.

**Решение:** `CGO_ENABLED=0` — чистый Go без C-зависимостей:
```bash
GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -ldflags="-s -w" -o agent.exe
```

### 11. go mod tidy не находит v0.2.19

**Симптом:** `go mod tidy` падает, т.к. v0.2.19 не в go.sum.

**Решение:** Принудительно:
```bash
go mod edit -require github.com/amnezia-vpn/amneziawg-go@v0.2.19
go mod download github.com/amnezia-vpn/amneziawg-go@v0.2.19
```

### 12. loadParams не вызывается до manageMenu

**Симптом:** После перезагрузки сервера или рестарта FastAPI веб-панель не видит AWG параметры (Jc, Jmin, S1 и т.д.).

**Причина:** Функция `loadParams()` не вызывается перед `manageMenu()`. Параметры из `/etc/amnezia/amneziawg/params` не загружаются, и переменные `SERVER_AWG_CONF`, `SERVER_AWG_NIC` остаются пустыми.

**Решение:**
```python
# В main.py — вызывать loadParams() на startup
@app.on_event("startup")
async def startup():
    load_params()  # ← обязательно до manageMenu
    start_cleanup_thread()
```

### 13. Префикс awg0-client- в именах конфигов

**Симптом:** Конфиги клиентов сохраняются с устаревшим префиксом `awg0-client-{name}.conf` вместо `{name}.conf`.

**Причина:** Код использовал старый шаблон `f"awg0-client-{name}.conf"`.

**Решение:** Заменить на `f"{name}.conf"`:
```python
fpath = f"/tmp/{name}.conf"
return FileResponse(fpath, filename=f"{name}.conf", media_type="application/octet-stream")
```

---

## 💡 ПОЛЕЗНЫЕ КОМАНДЫ

### AWG

```bash
# Статус
awg show awg0
awg show all dump
awg show awg0 dump
awg show awg0 transfer  # трафик по пирам

# Ядро
ip addr show awg0
ip link show awg0
ip route show | grep awg0

# Параметры
cat /etc/amnezia/amneziawg/params
cat /etc/amnezia/amneziawg/awg0.conf
```

### Systemd

```bash
systemctl status awg-web
systemctl restart awg-web
systemctl stop awg-web
journalctl -u awg-web -n 100 --no-pager -f
```

### Логи

```bash
tail -f /opt/awg-web/awg-web.log
grep -i error /opt/awg-web/awg-web.log
```

### Nginx

```bash
nginx -t
systemctl reload nginx
systemctl restart nginx
cat /etc/nginx/sites-enabled/default
```

### Python/FastAPI

```bash
# Прямой запуск (для отладки):
/opt/awg-web/.venv/bin/uvicorn main:app --host 0.0.0.0 --port 8586 --reload

# Проверка API:
curl -u ADMIN:sTr0nG!pAsS#9 https://vpn.example.com/api/status
curl -u ADMIN:sTr0nG!pAsS#9 https://vpn.example.com/api/agents
```

---

## 🔐 CREDENTIALS (PRODUCTION)

| Ресурс | Хост | Порт | Логин | Пароль |
|--------|------|------|-------|--------|
| SSH сервер | 198.51.100.1 | 22 | root | xKq7mPn2RsT5 |
| Веб-панель | vpn.example.com | 443 | ADMIN | sTr0nG!pAsS#9 |
| AWG | 198.51.100.1 | 53602 | — | — |
| Агент client01 | 10.99.99.2 | 22 | client01 | aG0eNt#SeCrEt7 |

---

## 📁 ВАЖНЫЕ ФАЙЛЫ

| Файл | Назначение |
|------|-----------|
| `/opt/awg-web/main.py` | FastAPI приложение |
| `/opt/awg-web/awg_manager.py` | Управление AWG |
| `/opt/awg-web/build_agent.py` | Сборка агента .exe |
| `/opt/awg-web/templates/index.html` | Веб-интерфейс |
| `/opt/awg-web/agents/ssh_client01.json` | SSH credentials агента |
| `/opt/awg-web/agents/client01.exe` | Бинарник агента |
| `/opt/awg-web/agents/desktop_client01.png` | Скриншот |
| `/etc/amnezia/amneziawg/awg0.conf` | AWG конфиг |
| `/etc/amnezia/amneziawg/params` | AWG 2.0 параметры |
| `/etc/nginx/sites-enabled/default` | Nginx конфиг |
| `/etc/nginx/.htpasswd` | Basic Auth файл |
| `/root/client01.conf` | Клиентский конфиг (backup) |
| `/etc/systemd/system/awg-web.service` | Systemd сервис |
| `C:\all\awg-deploy\deploy.sh` | Скрипт развёртывания |
| `C:\all\awg-deploy\AWG_SKILL.md` | SKILL-документ |
| `C:\all\awg-deploy\AWG_PROMPT.md` | Данный PROMPT-документ |

PROMPT

    cat > "/root/awg-manag/AWG_SKILL.md" << 'SKILL'
# AmneziaWG Full Stack Skill (Ubuntu 24.04 + Windows Agent)

## Architecture

```
[Internet] ←→ [Ubuntu Server 24.04] ←AWG tunnel→ [Windows PC (Agent)]
                     │
               nginx :80  — heartbeat, ACME challenge
nginx :8585 — HTTPS + Basic Auth → FastAPI :8586
               nginx :443 — HTTPS + Basic Auth → FastAPI :8586
                     │
               FastAPI (main.py + awg_manager.py)
                     │
               awg (AmneziaWG kernel module) — интерфейс awg0
```

**Ключевые принципы:**

- **ТОЛЬКО AmneziaWG**, НИКАКОГО WireGuard. Никаких `wg`, `wg-quick`, `wireguard` — ни в коде, ни в командах, ни в конфигах.
- **AllowedIPs** = `10.99.99.0/24, fd42:42:42::/64` (только туннельная подсеть). **НИКОГДА** `0.0.0.0/0, ::/0`.
- **Address клиента = /24** (`10.66.66.x/24`), НЕ `/32`. Windows не добавляет connected route для `/32`.
- **amneziawg-go строго v0.2.19**. Более новые версии ломают AWG 2.0.
- **SSH в агенте** — парольная аутентификация (Go `golang.org/x/crypto/ssh`), НЕ ключи.
- **S3, S4** обязательны. **I1-I5** — только если заданы (опционально, включаются в UAPI по наличию).
- **Печать/команды с пайпами** — только PowerShell `-EncodedCommand` (base64 UTF-16LE). Никогда `cmd /c` с `|`.

## Параметры AWG 2.0

Все параметры обязательны. S3/S4/I1-I5 поддерживаются начиная с `amneziawg-go@v0.2.19`:

```ini
# /etc/amnezia/amneziawg/params
Jc=10
Jmin=50
Jmax=1000
S1=26
S2=45
S3=129
S4=21
H1=<random1>
H2=<random2>
H3=<random3>
H4=<random4>
```

Где H1-H4 — случайные 32-битные числа в десятичном формате (например `189274651-189274651`).
I1-I5 — двоичные конфигурации в hex, генерируемые при первом запуске AWG.

В UAPI эти параметры передаются в hex-формате (base64 → hex конвертация).

## Структура файлов на сервере

```
/etc/amnezia/amneziawg/
  ├── params              # Параметры AWG в формате KEY=VALUE
  └── awg0.conf           # [Interface] + [Peer]... блоки

/opt/awg-web/
  ├── main.py             # FastAPI приложение: эндпоинты, share, cleanup thread
  ├── awg_manager.py      # Класс AWGManager: CRUD клиентов через awg set/remove
  ├── build_agent.py      # Сборщик Go-агента: template → go build → .exe
  ├── templates/
  │   └── index.html      # Веб-интерфейс (HTML+JS, таблицы, кнопки, модалки)
  ├── agents/             # Скомпилированные .exe + ssh_*.json credentials
  ├── agent_src/          # Временная директория для сборки Go
  │   ├── main.go         # Шаблон агента (с плейсхолдерами)
  │   ├── go.mod
  │   └── go.sum
  └── wintun.dll          # wintun драйвер (не копируется в agent_src, встраивается в .exe)
```

## API Эндпоинты (FastAPI :8586)

### Status & Web UI

| Метод | Путь | Аутентификация | Описание |
|-------|------|----------------|----------|
| GET | `/` | Basic Auth | Веб-панель (HTML) |
| GET | `/api/status` | Basic Auth | Статус сервера, клиенты, агенты (JSON) |

### Clients

| Метод | Путь | Описание |
|-------|------|----------|
| POST | `/api/clients` | `{"name":"client01"}` → создаёт клиента, peer, конфиг |
| DELETE | `/api/clients/{name}` | Удаляет peer из ядра + из конфига + все файлы |
| GET | `/api/clients/{name}/config` | Текст .conf в ответе |
| GET | `/api/clients/{name}/config/download` | .conf файл для скачивания |
| GET | `/api/clients/{name}/config/qr` | PNG QR-код (qrencode) |

### Agents

| Метод | Путь | Описание |
|-------|------|----------|
| POST | `/api/clients/{name}/agent/build` | Сборка .exe (~60 сек, асинхронно) |
| GET | `/api/clients/{name}/agent/download` | Скачать агента .exe |
| GET | `/api/clients/{name}/agent/ssh` | JSON с SSH credentials |
| GET | `/api/agents` | Список всех агентов (имена, IP, статус) |
| DELETE | `/api/agents/{name}` | Удалить запись агента |

### System (без Basic Auth)

| Метод | Путь | Описание |
|-------|------|----------|
| POST | `/api/agents/heartbeat` | Heartbeat от агента (30 сек) |
| POST | `/api/share?file=PATH` | Создать временную ссылку (4 мин) |
| GET | `/api/share/{token}` | Скачать файл по временной ссылке |

## add_client() — полный алгоритм (awg_manager.py)

```python
# Упрощённая логика:
def add_client(name):
    # 1. Генерация ключей
    priv, pub = awg_genkey()       # private + public
    ps_priv, ps_pub = awg_genpsk() # preshared

    # 2. Выбор IP
    next_octet = next_free_ip(nic)  # первый свободный /24 в подсети
    ipv4 = f"10.99.99.{next_octet}/24"
    ipv6 = f"fd42:42:42::{next_octet}/64"

    # 3. Чтение /etc/amnezia/amneziawg/awg0.conf
    config = read_awg_conf()

    # 4. Добавление [Peer] в конфиг
    #    ВАЖНО: AllowedIPs в awg0.conf = /32 для IPv4, /128 для IPv6
    peer_block = f"""
# Name = {name}
[Peer]
PublicKey = {pub}
PresharedKey = {ps_priv}
AllowedIPs = {ipv4.split('/')[0]}/32,{ipv6.split('/')[0]}/128
"""
    config += peer_block
    write_awg_conf(config)

    # 5. Регистрация в ядре через ВРЕМЕННЫЙ ФАЙЛ
    #    НЕ через process substitution — /bin/sh не поддерживает <()
    with tempfile.NamedTemporaryFile(mode='w', delete=False) as f:
        f.write(ps_priv)
        tmpfile = f.name
    subprocess.run([
        "awg", "set", nic, "peer", pub,
        "preshared-key", tmpfile,
        "allowed-ips", f"{ipv4.split('/')[0]}/32,{ipv6.split('/')[0]}/128"
    ])
    os.unlink(tmpfile)

    # 6. Генерация клиентского конфига
    #    ВАЖНО: Address = /24, AllowedIPs = подсеть
    client_conf = f"""[Interface]
PrivateKey = {priv}
Address = {ipv4},{ipv6}
DNS = {dns}
Jc = {jc}
Jmin = {jmin}
Jmax = {jmax}
S1 = {s1}
S2 = {s2}
S3 = {s3}
S4 = {s4}
H1 = {h1}
H2 = {h2}
H3 = {h3}
H4 = {h4}
I1 = {i1}
I2 = {i2}
I3 = {i3}
I4 = {i4}
I5 = {i5}

[Peer]
PublicKey = {server_pub}
PresharedKey = {ps_pub}
AllowedIPs = 10.99.99.0/24, fd42:42:42::/64
Endpoint = {server_ip}:{server_port}
PersistentKeepalive = 25
"""
    save_client_conf(name, client_conf)

    # 7. SSH credentials (для будущего агента)
    ssh_pass = secrets.token_urlsafe(16)
    save_ssh_creds(name, ssh_pass)

    return {"name": name, "ipv4": ipv4, "ipv6": ipv6, ...}
```

**Детали:**

- `next_free_ip()` парсит `awg show all dump` (или `awg show awg0 dump`) чтобы найти занятые IP
- Если IP не определён (первый клиент) — стартует с `2` (`.1` — сам сервер)
- `awg set` НЕ поддерживает `/24` в allowed-ips — только `/32` и `/128`
- Пароль SSH credentials генерируется через `secrets.token_urlsafe(16)`

## revoke_client() — полный алгоритм (awg_manager.py)

```python
def revoke_client(name):
    # 1. Парсинг awg0.conf — поиск блока # Name = {name}
    #    Конфиг в формате INI: секции [Peer] разделяются пустыми строками
    blocks = parse_awg_conf_blocks()
    target = None
    for block in blocks:
        if f"# Name = {name}" in block:
            target = block
            break
    if not target:
        return {"error": "Client not found"}

    # 2. Извлечение публичного ключа из блока
    pubkey = extract_pubkey(target)

    # 3. Удаление из ядра
    subprocess.run(["awg", "set", nic, "peer", pubkey, "remove"])

    # 4. Удаление блока из конфига
    blocks.remove(target)
    write_awg_conf_blocks(blocks)

    # 5. Удаление файлов
    #    - /opt/awg-web/clients/{name}.conf
    #    - /opt/awg-web/agents/{name}.exe (если существует)
    #    - /opt/awg-web/agents/ssh_{name}.json (если существует)
    try_remove(f"/opt/awg-web/clients/{name}.conf")
    try_remove(f"/opt/awg-web/agents/{name}.exe")
    try_remove(f"/opt/awg-web/agents/ssh_{name}.json")

    return {"status": "ok", "peer_removed": pubkey}
```

**Важно:** `awg set ... peer ... remove` удаляет peer только из runtime (ядра). Если не удалить из awg0.conf, при перезапуске интерфейса peer появится снова.

## Сборка агента (build_agent.py)

### Go-шаблон агента (main.go)

Агент — Go-программа для Windows, которая:

1. **UAPI конфигурация** — подключается к `\\.\pipe\ProtectedPrefix\Nsi\AmneziaWG\awg0`
2. **Создание/Up интерфейса** — через `tun.CreateTUN(TUN_NAME, 1420)`
3. **Установка IP** — `netsh interface ip add address "awg0" 10.66.66.x/24`
4. **Маршруты** — для каждого AllowedIPs (кроме адреса самого интерфейса):

```go
// IPv4 route
cmd := exec.Command("netsh", "interface", "ip", "add", "route",
    "prefix=10.99.99.0/24", "interface="+TUN_NAME, "metric=1")
// fallback
cmd = exec.Command("route", "add", "10.66.66.0", "mask", "255.255.255.0", "0.0.0.0", "metric", "1")

// IPv6 route  
cmd = exec.Command("netsh", "interface", "ipv6", "add", "route",
    "fd42:42:42::/64", TUN_NAME, "metric=1")
// fallback
cmd = exec.Command("route", "add", "-6", "fd42:42:42::/64", "awg0", "metric", "1")
```

5. **SSH-сервер** (goroutine):

```go
func startSSH() {
    config := &ssh.ServerConfig{
        PasswordCallback: func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
            if c.User() == sshUsername && string(pass) == sshPassword {
                return nil, nil
            }
            return nil, fmt.Errorf("auth failed")
        },
    }
    // bind retry 20×500ms
    for i := 0; i < 20; i++ {
        listener, err = net.Listen("tcp", TUN_IP+":22")
        if err == nil {
            break
        }
        time.Sleep(500 * time.Millisecond)
    }
    // accept + handle connections
}
```

6. **SSH exec handler:**

```go
func handleExec(conn ssh.Conn, payload struct{ Command string }) {
    cmd := exec.Command("cmd.exe", "/C", payload.Command)
    // Если команда содержит пайпы — можно определить и переключиться
    // на PowerShell -EncodedCommand, но в реальности все сложные команды
    // уже передаются закодированными
    var stdout, stderr bytes.Buffer
    cmd.Stdout = &stdout
    cmd.Stderr = &stderr
    err := cmd.Run()
    // Отправка результата обратно через SSH канал
}
```

7. **Heartbeat** (goroutine):

```go
func startHeartbeat() {
    for {
        time.Sleep(30 * time.Second)
        http.PostForm(
            "http://server/api/agents/heartbeat",
            url.Values{"name": {clientName}, "ip": {localIP}},
        )
    }
}
```

### Компиляция

```python
# build_agent.py — ключевые шаги:
def build_agent(name):
    # 1. Подготовка agent_src
    shutil.copytree("agent_tmpl", agent_src_dir)

    # 2. Замена плейсхолдеров в main.go
    with open(f"{agent_src_dir}/main.go") as f:
        content = f.read()
    content = content.replace("CLIENT_NAME_PLACEHOLDER", name)
    content = content.replace("SERVER_PUB_IP_PLACEHOLDER", server_ip)
    # ... все остальные плейсхолдеры ...

    # 3. Встраивание wintun.dll
    with open("wintun.dll", "rb") as f:
        dll_b64 = base64.b64encode(f.read()).decode()
    content = content.replace("WINTUN_DLL_BASE64_PLACEHOLDER", dll_b64)
    # В Go: wintunDLL = decoded base64 → WriteFile → wintun.LoadFromDLL()

    with open(f"{agent_src_dir}/main.go", "w") as f:
        f.write(content)

    # 4. Pinned go.mod — ПРИНУДИТЕЛЬНО v0.2.19
    write_go_mod(f"""
module agent
go 1.21
require github.com/amnezia-vpn/amneziawg-go v0.2.19
// ... indirect deps ...
""")

    # 5. Кросс-компиляция
    env = os.environ.copy()
    env["GOOS"] = "windows"
    env["GOARCH"] = "amd64"
    env["CGO_ENABLED"] = "0"
    subprocess.run(["go", "mod", "tidy"], cwd=agent_src_dir, env=env)
    subprocess.run([
        "go", "build",
        "-ldflags=-s -w",
        "-o", f"/opt/awg-web/agents/{name}.exe",
    ], cwd=agent_src_dir, env=env)

    return f"/opt/awg-web/agents/{name}.exe"
```

**Важно:** `CGO_ENABLED=0` — обязателен для кросс-компиляции с Linux на Windows без mingw.

## SSH агента

### Подключение с сервера к агенту:

```python
import paramiko

ssh = paramiko.SSHClient()
ssh.set_missing_host_key_policy(paramiko.AutoAddPolicy())

# Чтение credentials из /opt/awg-web/agents/ssh_{name}.json
creds = json.load(open(f"/opt/awg-web/agents/ssh_{name}.json"))
# {"host": "10.66.66.x", "port": 22, "username": "...", "password": "..."}

ssh.connect(
    hostname=creds["host"],
    port=creds["port"],
    username=creds["username"],
    password=creds["password"],
    look_for_keys=False,
    allow_agent=False,
)

# ПРОСТАЯ команда (без пайпов):
stdin, stdout, stderr = ssh.exec_command("dir C:\\Users\\")
print(stdout.read().decode("cp866"))  # cmd.exe выдаёт CP866

# СЛОЖНАЯ команда (с пайпами) — через PowerShell -EncodedCommand:
# 1. Берём PowerShell команду
ps_command = """
Get-Process | Where-Object { $_.CPU -gt 10 } | Format-Table Name, CPU
"""
# 2. Кодируем в UTF-16LE → Base64
ps_bytes = ps_command.encode("utf-16le")
encoded = base64.b64encode(ps_bytes).decode()
# 3. Выполняем
cmd = f"powershell -NoProfile -EncodedCommand {encoded}"
stdin, stdout, stderr = ssh.exec_command(cmd)
print(stdout.read().decode("utf-8"))  # PowerShell выводит UTF-8
```

**Важно:** `ssh.exec_command()` в Go агенте делает `cmd.exe /C "{command}"`. Go оборачивает аргумент в `\"`, что ломает пайпы. Поэтому для пайпов — только PowerShell `-EncodedCommand`.

## Печать через SSH (детали)

### Проблема

```powershell
# НЕ РАБОТАЕТ — пайп ломается из-за \" от Go exec.Command
cmd /c echo "test" | Out-Printer -Name "Продажи-стол 2"
```

### Решение

```python
import base64

def print_via_ssh(ssh, printer_name, text):
    ps_script = f"""
$text = @"
{text}
"@
$file = "$env:TEMP\\print_job.txt"
[IO.File]::WriteAllText($file, $text, [Text.Encoding]::UTF8)
Get-Content $file -Encoding UTF8 | Out-Printer -Name "{printer_name}"
Remove-Item $file
"""
    # Кодируем в UTF-16LE → Base64
    encoded = base64.b64encode(ps_script.encode("utf-16le")).decode()
    cmd = f"powershell -NoProfile -EncodedCommand {encoded}"
    stdin, stdout, stderr = ssh.exec_command(cmd)
    return stdout.read().decode(), stderr.read().decode()
```

**Почему не `cmd /c echo ... > file`?**
- Китайские/русские символы в CP866 конвертируются неправильно
- PowerShell `Out-Printer` ожидает Windows-1251, а `echo` из cmd выдаёт CP866
- Решение через UTF-8 файл гарантирует правильную кодировку

**Имена принтеров на клиенте:**
- `Продажи-стол 2`
- `Продажи стол 01`
- `Продажи 2 стол`
- `Продажи - 02`
- Все — `Canon Generic Plus UFR II V240`

## Скриншот через SSH (детали)

### PowerShell скрипт на клиенте

```powershell
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$bounds = [Windows.Forms.Screen]::PrimaryScreen.Bounds
$bitmap = New-Object Drawing.Bitmap $bounds.Width, $bounds.Height
$graphics = [Drawing.Graphics]::FromImage($bitmap)
$graphics.CopyFromScreen($bounds.X, $bounds.Y, 0, 0, $bounds.Size)
$stream = New-Object IO.MemoryStream
$bitmap.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
$bytes = $stream.ToArray()
$stream.Close()
$graphics.Dispose()
$bitmap.Dispose()

# Вывод base64 в stdout (только stdout!)
[Convert]::ToBase64String($bytes)
```

### Python на сервере — получение и сохранение

```python
import re, base64

def screenshot_via_ssh(ssh, name):
    ps_script = """
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$bounds = [Windows.Forms.Screen]::PrimaryScreen.Bounds
$bitmap = New-Object Drawing.Bitmap $bounds.Width, $bounds.Height
$graphics = [Drawing.Graphics]::FromImage($bitmap)
$graphics.CopyFromScreen($bounds.X, $bounds.Y, 0, 0, $bounds.Size)
$stream = New-Object IO.MemoryStream
$bitmap.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
[Convert]::ToBase64String($stream.ToArray())
"""
    encoded = base64.b64encode(ps_script.encode("utf-16le")).decode()
    cmd = f"powershell -NoProfile -EncodedCommand {encoded}"
    stdin, stdout, stderr = ssh.exec_command(cmd)
    output = stdout.read().decode()

    # Извлекаем PNG base64 (между iVBOR и знаком =/конца)
    match = re.search(r'(iVBOR[A-Za-z0-9+/=]+)', output)
    if not match:
        raise Exception("Screenshot failed")

    png_data = base64.b64decode(match.group(1))
    save_path = f"/opt/awg-web/agents/desktop_{name}.png"
    with open(save_path, "wb") as f:
        f.write(png_data)

    return save_path
```

## Share endpoint (детали)

### Создание временной ссылки

```python
@app.post("/api/share")
async def share_file(file: str):
    if not os.path.exists(file):
        return {"error": "File not found"}

    # Генерация токена
    token = secrets.token_urlsafe(24)
    expires_at = time.time() + 240  # 4 минуты

    # Сохраняем в shared_files[token] = (path, expires_at)
    shared_files[token] = (file, expires_at)

    return {
        "url": f"https://{domain}/api/share/{token}",
        "token": token,
        "expires_in": 240,
        "file": os.path.basename(file),
    }
```

### Скачивание

```python
@app.get("/api/share/{token}")
async def get_shared_file(token: str):
    if token not in shared_files:
        raise HTTPException(status_code=404, detail="Link expired or invalid")
    file_path, expires_at = shared_files[token]

    if time.time() > expires_at:
        del shared_files[token]
        try_remove(file_path)
        raise HTTPException(status_code=404, detail="Link expired")

    return FileResponse(file_path, media_type="application/octet-stream")
```

### Cleanup thread

```python
def cleanup_shared_files():
    while True:
        time.sleep(30)
        now = time.time()
        expired = [t for t, (_, exp) in shared_files.items() if now > exp]
        for token in expired:
            file_path, _ = shared_files.pop(token)
            try_remove(file_path)
```

### Nginx конфиг для share

```nginx
# Отключаем Basic Auth для share endpoint
location /api/share/ {
    auth_basic off;
    proxy_pass http://127.0.0.1:8586;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
}
```

### Nginx — полный конфиг

```nginx
# ====== Порт 80 — heartbeat + ACME ======
server {
    listen 80;
    server_name vpn.example.com;

    location /api/agents/heartbeat {
        proxy_pass http://127.0.0.1:8586;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
    }

    location / {
        return 301 https://$host$request_uri;
    }

    location ~ /.well-known/acme-challenge {
        root /var/www/html;
    }
}

# ====== Порт 443 — основная панель ======
server {
    listen 443 ssl;
    server_name vpn.example.com;

    ssl_certificate /etc/letsencrypt/live/vpn.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/vpn.example.com/privkey.pem;

    auth_basic "Restricted";
    auth_basic_user_file /etc/nginx/.htpasswd;

    location /api/share/ {
        auth_basic off;
        proxy_pass http://127.0.0.1:8586;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
    }

    location /agents/ {
        alias /opt/awg-web/agents/;
    }

    location / {
        proxy_pass http://127.0.0.1:8586;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}

    # Port 8585 — HTTPS + Basic Auth, прокси на 127.0.0.1:8586
    server {
        listen 8585 ssl;
        server_name _;
        
        ssl_certificate /etc/letsencrypt/live/$domain/fullchain.pem;
        ssl_certificate_key /etc/letsencrypt/live/$domain/privkey.pem;
        
        auth_basic "Restricted";
        auth_basic_user_file /etc/nginx/.htpasswd;
        
        location / {
            proxy_pass http://127.0.0.1:8586;
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
        }
    }
```

## UAPI конфигурация в агенте (Go)

```go
func uapiSetConfig(clientConf clientConfig) error {
    pipePath := `\\.\pipe\ProtectedPrefix\Nsi\AmneziaWG\awg0`
    conn, err := uapi.Dial(pipePath)
    if err != nil {
        return fmt.Errorf("UAPI dial: %w", err)
    }
    defer conn.Close()

    // Базовая конфигурация
    config := fmt.Sprintf(`set=0
private_key=%s
listen_port=%d
jc=%s
jmin=%s
jmax=%s
s1=%s
s2=%s
s3=%s
s4=%s
h1=%s
h2=%s
h3=%s
h4=%s
i1=%s
i2=%s
i3=%s
i4=%s
i5=%s
`, b64ToHex(clientConf.PrivateKey),
        clientConf.ListenPort,
        hexJc, hexJmin, hexJmax, hexS1, hexS2, hexS3, hexS4,
        hexH1, hexH2, hexH3, hexH4,
        hexI1, hexI2, hexI3, hexI4, hexI5)

    err = uapi.SetConfig(conn, config)
    if err != nil {
        return fmt.Errorf("UAPI set config: %w", err)
    }

    // Peer
    peerConfig := fmt.Sprintf(`set=0
public_key=%s
preshared_key=%s
allowed_ip=%s
endpoint=%s:%d
persistent_keepalive_interval=25
`, b64ToHex(clientConf.ServerPubKey),
        b64ToHex(clientConf.PresharedKey),
        clientConf.AllowedIPs,
        clientConf.ServerIP, clientConf.ServerPort)

    err = uapi.SetConfig(conn, peerConfig)
    if err != nil {
        return fmt.Errorf("UAPI set peer: %w", err)
    }

    return nil
}
```

**Функция b64ToHex:**

```go
func b64ToHex(b64 string) string {
    decoded, err := base64.StdEncoding.DecodeString(b64)
    if err != nil {
        return ""
    }
    return hex.EncodeToString(decoded)
}
```

## Маршруты — детали

```go
func setupRoutes() {
    for _, route := range routes {
        if isIPv4(route) {
            // netsh — основной способ
            cmd := exec.Command("netsh", "interface", "ip", "add", "route",
                fmt.Sprintf("prefix=%s", route),
                "interface="+TUN_NAME,
                "metric=1")
            err := cmd.Run()
            if err != nil {
                // fallback на route add
                exec.Command("route", "add",
                    parseIPv4Network(route),
                    "mask", parseIPv4Mask(route),
                    "0.0.0.0",
                    "metric", "1").Run()
            }
        } else {
            cmd := exec.Command("netsh", "interface", "ipv6", "add", "route",
                route, TUN_NAME, "metric=1")
            err := cmd.Run()
            if err != nil {
                exec.Command("route", "add", "-6", route, "awg0",
                    "metric", "1").Run()
            }
        }
    }
}
```

## QR-код — детали

```python
@app.get("/api/clients/{name}/config/qr")
async def client_config_qr(name: str):
    config_path = f"/opt/awg-web/clients/{name}.conf"
    if not os.path.exists(config_path):
        raise HTTPException(status_code=404)

    # Читаем конфиг
    with open(config_path) as f:
        config_text = f.read()

    # Генерируем QR через qrencode
    proc = subprocess.run(
        ["qrencode", "-s", "8", "-t", "PNG", "-o", "-"],
        input=config_text.encode(),
        capture_output=True,
    )

    return Response(content=proc.stdout, media_type="image/png")
```

**Важно:** `-o -` обязателен. Без него qrencode пишет в файл, а не в stdout.

## Deploy.sh — структура

Скрипт интерактивный, задаёт вопросы и выполняет шаги:

```
1. Ввод IP сервера, порта AWG, подсети
   → по умолчанию: 53602, 10.99.99.0/24, fd42:42:42::/64

2. Параметры AWG 2.0
   → Jc, Jmin, Jmax, S1-S4 (с дефолтами 10/50/1000/26/45/129/21)
   → H1-H4 (рандомные, можно свои)
   → I1-I5 (можно оставить пустыми — сгенерятся)

3. DNS (по умолч. 1.1.1.1, 1.0.0.1)

4. Доменное имя (опционально)
   → если указано: certbot + nginx ssl
   → если нет: self-signed + nginx http

5. Логин/пароль веб-панели
   → для Basic Auth (.htpasswd)

6. Режим агента
   → встроенный SSH (пароль)
```

После ввода:
1. `apt install` всех зависимостей
2. Сборка AWG из исходников (ядро + tools)
3. Установка Go 1.23
4. sysctl настройки (forwarding, proxy_arp)
5. Создание и настройка `awg0` интерфейса
6. `awg set` всех параметров
7. Установка Python venv + FastAPI
8. Настройка nginx
9. Let's Encrypt + сертификаты
10. systemd сервис для awg-web

## Systemd service

```ini
# /etc/systemd/system/awg-web.service
[Unit]
Description=AWG Web Panel
After=network.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/awg-web
ExecStart=/opt/awg-web/.venv/bin/uvicorn main:app --host 127.0.0.1 --port 8586 --log-level info
Restart=on-failure
RestartSec=5
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=multi-user.target
```

## Веб-интерфейс (index.html)

Одностраничное приложение (без фреймворков) с таблицами:

### Таблица Server
- Interface: awg0
- Public Key
- Listen Port
- Подсеть
- Endpoint

### Таблица Clients
- Имя
- IPv4 / IPv6 адрес
- Конфиг (кнопки: текст, скачать, QR)
- Агент (кнопки: собрать, скачать, SSH creds)
- Действия (удалить)

### Таблица Agents
- Имя
- IP
- Статус (online/offline на основе heartbeat)
- Действия (удалить)

### Модальные окна
- Показать конфиг
- Показать QR-код
- Показать SSH credentials
- Подтверждение удаления

### JavaScript
- `fetch('/api/status')` каждые 10 секунд (auto-refresh)
- `fetch('/api/agents')` каждые 10 секунд
- POST через fetch для создания/удаления/сборки

## Heartbeat (детали)

**Агент (Go) — каждые 30 сек:**

```go
func heartbeatLoop() {
    for {
        time.Sleep(30 * time.Second)
        resp, err := http.PostForm(
            fmt.Sprintf("http://%s/api/agents/heartbeat", serverDomain),
            url.Values{
                "name": {clientName},
                "ip":   {localIP},
            },
        )
        if err != nil {
            log.Printf("Heartbeat failed: %v", err)
        } else {
            resp.Body.Close()
        }
    }
}
```

**Сервер (FastAPI) — запись времени последнего heartbeat:**

```python
@app.post("/api/agents/heartbeat")
async def agent_heartbeat(name: str = Form(...), ip: str = Form(...)):
    agent_heartbeats[name] = {
        "ip": ip,
        "last_seen": time.time(),
    }
    return {"status": "ok"}
```

**Статус агента (GET /api/agents):**

```python
@app.get("/api/agents")
async def list_agents():
    agents = []
    for f in os.listdir("/opt/awg-web/agents"):
        if f.startswith("ssh_") and f.endswith(".json"):
            name = f[4:-5]  # ssh_name.json → name
            creds = json.load(open(f"/opt/awg-web/agents/{f}"))
            hb = agent_heartbeats.get(name, {})
            last_seen = hb.get("last_seen", 0)
            is_online = (time.time() - last_seen) < 60  # 30 сек × 2
            agents.append({
                "name": name,
                "ip": creds.get("host", hb.get("ip", "unknown")),
                "online": is_online,
                "last_seen": last_seen,
            })
    return {"agents": agents}
```

## Проблемы и решения (полный список)

| # | Проблема | Причина | Решение |
|---|----------|---------|---------|
| 1 | Windows не добавляет route для IP | Windows не создаёт connected route для /32 | Использовать /24 в Address клиента |
| 2 | awg set падает с process substitution | /bin/sh на Ubuntu не поддерживает <() | Временный файл для preshared-key |
| 3 | AWG 2.0 не работает с новым amneziawg-go | Новые версии ломают S3/S4/I1 | Pinned v0.2.19 в go.mod |
| 4 | SSH bind失敗 | Интерфейс ещё не получил IP | Retry 20×500ms |
| 5 | qrencode не выводит изображение | Без -o - пишет в файл | Всегда -o - |
| 6 | Пайпы (|) не работают через SSH | Go exec.Command оборачивает аргументы в \" | PowerShell -EncodedCommand |
| 7 | Печать даёт кракозябры | cmd → CP866, Out-Printer → 1251 | UTF-8 файл → Get-Content → Out-Printer |
| 8 | Конфиг не открывается в телефоне | S3/S4/I1 не поддерживаются клиентами | ?compat=true удаляет эти строки |
| 9 | Регистрация через awg set не постоянна | Только runtime, не сохраняется в конфиг | Одновременно править awg0.conf |
| 10 | Временные файлы накапливаются | Cleanup только по таймауту | Cleanup thread каждые 30 сек |
| 11 | Кросс-компиляция не работает | CGO_ENABLED=1 требует mingw | CGO_ENABLED=0 + ldflags=-s -w |
| 12 | go mod tidy не может найти v0.2.19 | go.sum не тот | Принудительно require + go mod download |

## Credentials (Production)

| Ресурс | Данные |
|--------|--------|
| Сервер SSH | `198.51.100.1:22` root / `xKq7mPn2RsT5` |
| AWG порт | `53602` |
| Подсеть | `10.99.99.0/24`, `fd42:42:42::/64` |
| Веб-панель | `https://vpn.example.com/` login: `ADMIN`, pass: `sTr0nG!pAsS#9` |
| Агент client01 | IP: `10.99.99.2`, SSH пароль: `aG0eNt#SeCrEt7` |
| AWG params | Jc=10, Jmin=50, Jmax=1000, S1=26, S2=45, S3=129, S4=21 |

## Быстрые команды проверки

```bash
# AWG
awg show awg0
awg show all dump
cat /etc/amnezia/amneziawg/awg0.conf
cat /etc/amnezia/amneziawg/params

# Сервис
systemctl status awg-web
journalctl -u awg-web -n 30 --no-pager
tail -20 /opt/awg-web/awg-web.log

# Сеть
ip addr show awg0
ip link show awg0

# Перезапуск
systemctl restart awg-web

# Nginx
nginx -t
systemctl reload nginx
```

### loadParams()
Читает `/etc/amnezia/amneziawg/params`, устанавливает `SERVER_AWG_CONF`, `SERVER_AWG_NIC` и все `SERVER_AWG_*` переменные. Вызывается перед `manageMenu()` из main.

### change_web_port()
Меняет внешний HTTPS порт (8585) на новый. Выполняет `sed` в nginx конфиге, проверяет `nginx -t`, перезагружает nginx.

SKILL

    chmod +x "$WEB_DIR/awg_manager.py" "$WEB_DIR/main.py" "$WEB_DIR/build_agent.py"
    ok "Web panel source files written"
}

buildAgentFor() {
    local CLIENT_NAME="$1"
    local CLIENT_CONF="$2"
    local WEB_DIR="/opt/awg-web"
    local AGENTS_DIR="$WEB_DIR/agents"
    mkdir -p "$AGENTS_DIR"

    echo "Building Go agent for $CLIENT_NAME..."
    "$WEB_DIR/.venv/bin/python3" -c "
import sys; sys.path.insert(0, '$WEB_DIR')
from awg_manager import get_client_config, load_params
import json, os
params = load_params()
conf = get_client_config('$CLIENT_NAME')
if not conf:
    print('ERROR: Config not found')
    sys.exit(1)
import importlib.util
spec = importlib.util.spec_from_file_location('build_agent', '/opt/awg-web/build_agent.py')
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
success = mod.build_agent('$CLIENT_NAME', conf, params, 'admin', None)
if not success:
    print('ERROR: Build failed')
    sys.exit(1)
creds_path = '$AGENTS_DIR/ssh_$CLIENT_NAME.json'
if os.path.exists(creds_path):
    with open(creds_path) as f:
        creds = json.load(f)
    print('SSH: ' + creds['username'] + ' / ' + creds['password'])
"
}


# ============================================================================
#  FULL INSTALL (AmneziaWG + Web Panel) — real, executable
# ============================================================================
installAmneziaWG() {
    info "Starting full AmneziaWG + Web Panel installation"

    # ---------- 1. Ask parameters (identical to amneziawg_v2.0-install-SRC) ----------
    SERVER_PUB_IP=$(curl -s ifconfig.me)
    if [[ -z ${SERVER_PUB_IP} ]]; then
        SERVER_PUB_IP=$(curl -s ipv6.icanhazip.com)
    fi
    read -rp "Public IPv4 address: " -e -i "${SERVER_PUB_IP}" SERVER_PUB_IP
    SERVER_PUB_NIC="$(ip -4 route ls | grep default | grep -Po '(?<=dev )(\S+)' | head -1)"
    read -rp "Public interface: " -e -i "${SERVER_PUB_NIC}" SERVER_PUB_NIC
    SERVER_AWG_NIC="awg0"
    read -rp "WireGuard/AWG interface name: " -e -i "${SERVER_AWG_NIC}" SERVER_AWG_NIC
    SERVER_AWG_IPV4="10.99.99.1"
    read -rp "Server's WireGuard/AWG IPv4: " -e -i "${SERVER_AWG_IPV4}" SERVER_AWG_IPV4
    SERVER_AWG_IPV6="fd42:42:42::1"
    read -rp "Server's WireGuard/AWG IPv6: " -e -i "${SERVER_AWG_IPV6}" SERVER_AWG_IPV6
    SERVER_PORT=53602
    read -rp "Server's WireGuard/AWG port [1-65535]: " -e -i "${SERVER_PORT}" SERVER_PORT
    CLIENT_DNS_1="1.1.1.1"
    read -rp "First DNS resolver to use for the clients: " -e -i "${CLIENT_DNS_1}" CLIENT_DNS_1
    CLIENT_DNS_2="1.0.0.1"
    read -rp "Second DNS resolver to use for the clients (optional): " -e -i "${CLIENT_DNS_2}" CLIENT_DNS_2
    ALLOWED_IPS="10.99.99.0/24, fd42:42:42::/64"
    read -rp "Allowed IPs (for the client): " -e -i "${ALLOWED_IPS}" ALLOWED_IPS
    KEEPALIVE="15"
    read -rp "Client's Keepalive (seconds, 0 to disable): " -e -i "${KEEPALIVE}" KEEPALIVE
    SERVER_AWG_JC=10
    read -rp "JC (0-20, 0 to disable): " -e -i "${SERVER_AWG_JC}" SERVER_AWG_JC
    SERVER_AWG_JMIN=50
    read -rp "JMIN (0-40, 0 to disable): " -e -i "${SERVER_AWG_JMIN}" SERVER_AWG_JMIN
    SERVER_AWG_JMAX=1000
    read -rp "JMAX (10-4000, 0 to disable): " -e -i "${SERVER_AWG_JMAX}" SERVER_AWG_JMAX
    SERVER_AWG_S1=26
    read -rp "S1 (0-200, 0 to disable): " -e -i "${SERVER_AWG_S1}" SERVER_AWG_S1
    SERVER_AWG_S2=45
    read -rp "S2 (0-200, 0 to disable): " -e -i "${SERVER_AWG_S2}" SERVER_AWG_S2
    SERVER_AWG_S3=129
    read -rp "S3 (0-200, 0 to disable): " -e -i "${SERVER_AWG_S3}" SERVER_AWG_S3
    SERVER_AWG_S4=21
    read -rp "S4 (0-200, 0 to disable): " -e -i "${SERVER_AWG_S4}" SERVER_AWG_S4
    DEFAULT_I1="<b 0x084481800001000300000000077469636b65747306776964676574096b696e6f706f69736b0272750000010001c00c0005000100000039001806776964676574077469636b6574730679616e646578c025c0390005000100000039002b1765787465726e616c2d7469636b6574732d776964676574066166697368610679616e646578036e657400c05d000100010000001c000457fafe25>"
    read -rp "I1 (hex, Enter = default): " -e -i "${DEFAULT_I1}" SERVER_AWG_I1
    [ -z "${SERVER_AWG_I1}" ] && SERVER_AWG_I1="${DEFAULT_I1}"
    read -rp "I2 (hex, Enter = empty): " SERVER_AWG_I2
    read -rp "I3 (hex, Enter = empty): " SERVER_AWG_I3
    read -rp "I4 (hex, Enter = empty): " SERVER_AWG_I4
    read -rp "I5 (hex, Enter = empty): " SERVER_AWG_I5
    # H1-H4: random non-overlapping ranges (identical to amneziawg_v2.0-install-SRC)
    RANGE_SIZE=100000000; MIN_VAL=5; MAX_VAL=2147483647; GAP=1
    RAW_AVAILABLE=$((MAX_VAL - MIN_VAL - GAP * 3))
    AVAILABLE_RANGE=$((RAW_AVAILABLE - RAW_AVAILABLE % 4))
    SEGMENT_SIZE=$((AVAILABLE_RANGE / 4))
    RANDOM_OFFSET_MAX=$((SEGMENT_SIZE - RANGE_SIZE))
    if command -v shuf >/dev/null 2>&1; then
      H1_START=$((MIN_VAL + $(shuf -i0-${RANDOM_OFFSET_MAX} -n1)))
      H2_START=$((MIN_VAL + SEGMENT_SIZE + GAP + $(shuf -i0-${RANDOM_OFFSET_MAX} -n1)))
      H3_START=$((MIN_VAL + (SEGMENT_SIZE + GAP) * 2 + $(shuf -i0-${RANDOM_OFFSET_MAX} -n1)))
      H4_SEGMENT_START=$((MIN_VAL + (SEGMENT_SIZE + GAP) * 3))
      H4_SEGMENT_MAX_START=$((MAX_VAL - RANGE_SIZE))
      (( H4_SEGMENT_START > H4_SEGMENT_MAX_START )) && H4_SEGMENT_START=${H4_SEGMENT_MAX_START}
      H4_RANDOM_OFFSET_MAX=$((MAX_VAL - H4_SEGMENT_START - RANGE_SIZE))
      (( H4_RANDOM_OFFSET_MAX < 0 )) && H4_RANDOM_OFFSET_MAX=0
      H4_START=$((H4_SEGMENT_START + $(shuf -i0-${H4_RANDOM_OFFSET_MAX} -n1)))
    else
      H1_START=$((MIN_VAL + RANDOM % (RANDOM_OFFSET_MAX + 1)))
      H2_START=$((MIN_VAL + SEGMENT_SIZE + GAP + RANDOM % (RANDOM_OFFSET_MAX + 1)))
      H3_START=$((MIN_VAL + (SEGMENT_SIZE + GAP) * 2 + RANDOM % (RANDOM_OFFSET_MAX + 1)))
      H4_SEGMENT_START=$((MIN_VAL + (SEGMENT_SIZE + GAP) * 3))
      H4_SEGMENT_MAX_START=$((MAX_VAL - RANGE_SIZE))
      (( H4_SEGMENT_START > H4_SEGMENT_MAX_START )) && H4_SEGMENT_START=${H4_SEGMENT_MAX_START}
      H4_RANDOM_OFFSET_MAX=$((MAX_VAL - H4_SEGMENT_START - RANGE_SIZE))
      (( H4_RANDOM_OFFSET_MAX < 0 )) && H4_RANDOM_OFFSET_MAX=0
      H4_START=$((H4_SEGMENT_START + RANDOM % (H4_RANDOM_OFFSET_MAX + 1)))
    fi
    H1_MIN=${H1_START}; H1_MAX=$((H1_START + RANGE_SIZE))
    H2_MIN=${H2_START}; H2_MAX=$((H2_START + RANGE_SIZE))
    H3_MIN=${H3_START}; H3_MAX=$((H3_START + RANGE_SIZE))
    H4_MIN=${H4_START}; H4_MAX=$((H4_START + RANGE_SIZE))
    read -rp "Server AmneziaWG H1 [5-2147483647] (format: min-max or single value): " -e -i "${H1_MIN}-${H1_MAX}" SERVER_AWG_H1
    read -rp "Server AmneziaWG H2 [5-2147483647] (format: min-max or single value): " -e -i "${H2_MIN}-${H2_MAX}" SERVER_AWG_H2
    read -rp "Server AmneziaWG H3 [5-2147483647] (format: min-max or single value): " -e -i "${H3_MIN}-${H3_MAX}" SERVER_AWG_H3
    read -rp "Server AmneziaWG H4 [5-2147483647] (format: min-max or single value): " -e -i "${H4_MIN}-${H4_MAX}" SERVER_AWG_H4
    read -rp "Domain (for Let's Encrypt, or empty for self-signed): " DOMAIN
    WEB_USER="admin"
    read -rp "Web panel username [admin]: " -e -i "${WEB_USER}" WEB_USER
    read -s -rp "Web panel password: " WEB_PASS
    echo ""
    [ -z "${WEB_PASS}" ] && WEB_PASS="admin"

    # ---------- 2. Packages ----------
    info "Installing system packages"
    apt-get update -y
    apt-get install -y make gcc net-tools resolvconf git python3 python3-pip \
        python3-venv nginx certbot qrencode ca-certificates curl wget dkms

    # ---------- 3. Go (needed to build Windows agent) ----------
    info "Installing Go"
    if ! command -v go >/dev/null 2>&1; then
        wget -q "https://go.dev/dl/go1.24.4.linux-amd64.tar.gz" -O /tmp/go.tgz
        tar -C /usr/local -xzf /tmp/go.tgz
        rm -f /tmp/go.tgz
    fi
    export PATH=$PATH:/usr/local/go/bin

    # ---------- 4. Build AmneziaWG kernel module + tools ----------
    info "Building AmneziaWG kernel module (dkms)"
    KERNEL_VER=$(uname -r)
    apt-get install -y "linux-headers-${KERNEL_VER}"
    mkdir -p ~/awg-src && cd ~/awg-src
    rm -rf amneziawg-linux-kernel-module
    git clone https://github.com/amnezia-vpn/amneziawg-linux-kernel-module.git
    cd ~/awg-src/amneziawg-linux-kernel-module/src
    make dkms-install
    dkms add -m amneziawg -v 1.0.0 2>/dev/null || true
    dkms build -m amneziawg -v 1.0.0 2>/dev/null || true
    dkms install -m amneziawg -v 1.0.0 2>/dev/null || true
    cd ~/awg-src
    rm -rf amneziawg-tools
    git clone --depth 1 https://github.com/amnezia-vpn/amneziawg-tools.git
    cd ~/awg-src/amneziawg-tools/src
    make && make install
    cd ~
    modprobe amneziawg 2>/dev/null || true
    # NOTE: 'ip link help' does NOT list 'awg'/'amneziawg' type even when module works.
    # Do NOT gate on it — use 'ip link add dev X type amneziawg' (module registers 'amneziawg', not 'awg').
    info "AmneziaWG module loaded: $(lsmod | grep -q amneziawg && echo yes || echo no)"

    # ---------- 5. Sysctl ----------
    info "Configuring sysctl (IP forwarding)"
    grep -q "net.ipv4.ip_forward=1" /etc/sysctl.conf || echo "net.ipv4.ip_forward=1" >> /etc/sysctl.conf
    grep -q "net.ipv6.conf.all.forwarding=1" /etc/sysctl.conf || echo "net.ipv6.conf.all.forwarding=1" >> /etc/sysctl.conf
    sysctl -p

    # Fix DNS: systemd-resolved stub (127.0.0.53) may fail to resolve github.com,
    # breaking 'go mod download' for agent build. Use public resolvers directly.
    info "Configuring DNS (public resolvers)"
    rm -f /etc/resolv.conf
    printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\n" > /etc/resolv.conf

    # ---------- 6. AWG interface + keys ----------
    info "Creating ${SERVER_AWG_NIC} interface"
    mkdir -p /etc/amnezia/amneziawg
    ip link add dev ${SERVER_AWG_NIC} type amneziawg 2>/dev/null || true

    awg genkey | tee /etc/amnezia/amneziawg/privatekey | awg pubkey > /etc/amnezia/amneziawg/publickey
    awg set ${SERVER_AWG_NIC} private-key /etc/amnezia/amneziawg/privatekey
    awg set ${SERVER_AWG_NIC} listen-port ${SERVER_PORT}
    awg set ${SERVER_AWG_NIC} jc ${SERVER_AWG_JC}
    awg set ${SERVER_AWG_NIC} jmin ${SERVER_AWG_JMIN}
    awg set ${SERVER_AWG_NIC} jmax ${SERVER_AWG_JMAX}
    awg set ${SERVER_AWG_NIC} s1 ${SERVER_AWG_S1}
    awg set ${SERVER_AWG_NIC} s2 ${SERVER_AWG_S2}
    awg set ${SERVER_AWG_NIC} s3 ${SERVER_AWG_S3}
    awg set ${SERVER_AWG_NIC} s4 ${SERVER_AWG_S4}
    # NOTE: i1 is NOT applied via 'awg set' (module rejects hex-string format inline).
    # It is applied via 'awg-quick up' (awg setconf) below, which accepts I1=<b 0x...>.
    [ -n "${SERVER_AWG_I2}" ] && awg set ${SERVER_AWG_NIC} i2 ${SERVER_AWG_I2}
    [ -n "${SERVER_AWG_I3}" ] && awg set ${SERVER_AWG_NIC} i3 ${SERVER_AWG_I3}
    [ -n "${SERVER_AWG_I4}" ] && awg set ${SERVER_AWG_NIC} i4 ${SERVER_AWG_I4}
    [ -n "${SERVER_AWG_I5}" ] && awg set ${SERVER_AWG_NIC} i5 ${SERVER_AWG_I5}

    # H1-H4 (from questions; fallback to default ranges if empty)
    [ -z "${SERVER_AWG_H1}" ] && SERVER_AWG_H1="5-100000005"
    [ -z "${SERVER_AWG_H2}" ] && SERVER_AWG_H2="100000006-200000006"
    [ -z "${SERVER_AWG_H3}" ] && SERVER_AWG_H3="200000007-300000007"
    [ -z "${SERVER_AWG_H4}" ] && SERVER_AWG_H4="300000008-400000008"
    awg set ${SERVER_AWG_NIC} h1 ${SERVER_AWG_H1}
    awg set ${SERVER_AWG_NIC} h2 ${SERVER_AWG_H2}
    awg set ${SERVER_AWG_NIC} h3 ${SERVER_AWG_H3}
    awg set ${SERVER_AWG_NIC} h4 ${SERVER_AWG_H4}

    # params file (consumed by web panel + scripts)
    cat > /etc/amnezia/amneziawg/params <<EOF
SERVER_AWG_NIC='${SERVER_AWG_NIC}'
SERVER_PUB_IP='${SERVER_PUB_IP}'
SERVER_PUB_NIC='${SERVER_PUB_NIC}'
SERVER_PORT='${SERVER_PORT}'
SERVER_PUB_KEY='$(cat /etc/amnezia/amneziawg/publickey)'
SERVER_AWG_IPV4='${SERVER_AWG_IPV4}'
SERVER_AWG_IPV6='${SERVER_AWG_IPV6}'
SERVER_AWG_JC='${SERVER_AWG_JC}'
SERVER_AWG_JMIN='${SERVER_AWG_JMIN}'
SERVER_AWG_JMAX='${SERVER_AWG_JMAX}'
SERVER_AWG_S1='${SERVER_AWG_S1}'
SERVER_AWG_S2='${SERVER_AWG_S2}'
SERVER_AWG_S3='${SERVER_AWG_S3}'
SERVER_AWG_S4='${SERVER_AWG_S4}'
SERVER_AWG_I1='${SERVER_AWG_I1}'
SERVER_AWG_I2='${SERVER_AWG_I2}'
SERVER_AWG_I3='${SERVER_AWG_I3}'
SERVER_AWG_I4='${SERVER_AWG_I4}'
SERVER_AWG_I5='${SERVER_AWG_I5}'
SERVER_AWG_H1='${SERVER_AWG_H1}'
SERVER_AWG_H2='${SERVER_AWG_H2}'
SERVER_AWG_H3='${SERVER_AWG_H3}'
SERVER_AWG_H4='${SERVER_AWG_H4}'
CLIENT_DNS_1='${CLIENT_DNS_1}'
CLIENT_DNS_2='${CLIENT_DNS_2}'
ALLOWED_IPS='${ALLOWED_IPS}'
KEEPALIVE='${KEEPALIVE}'
WEB_USER='${WEB_USER}'
WEB_PASS='${WEB_PASS}'
EOF

    # awg0.conf (server-side config with empty [Peer] section managed later)
    cat > /etc/amnezia/amneziawg/awg0.conf <<EOF
[Interface]
PrivateKey = $(cat /etc/amnezia/amneziawg/privatekey)
ListenPort = ${SERVER_PORT}
Address = ${SERVER_AWG_IPV4}/24, ${SERVER_AWG_IPV6}/64
DNS = ${CLIENT_DNS_1}, ${CLIENT_DNS_2}
Jc = ${SERVER_AWG_JC}
Jmin = ${SERVER_AWG_JMIN}
Jmax = ${SERVER_AWG_JMAX}
S1 = ${SERVER_AWG_S1}
S2 = ${SERVER_AWG_S2}
S3 = ${SERVER_AWG_S3}
S4 = ${SERVER_AWG_S4}
I1 = ${SERVER_AWG_I1}
${SERVER_AWG_I2:+I2 = ${SERVER_AWG_I2}}
${SERVER_AWG_I3:+I3 = ${SERVER_AWG_I3}}
${SERVER_AWG_I4:+I4 = ${SERVER_AWG_I4}}
${SERVER_AWG_I5:+I5 = ${SERVER_AWG_I5}}
H1 = ${SERVER_AWG_H1}
H2 = ${SERVER_AWG_H2}
H3 = ${SERVER_AWG_H3}
H4 = ${SERVER_AWG_H4}
EOF

    # Persist interface via awg-quick (applies I1 through setconf - module rejects inline i1)
    cp /etc/amnezia/amneziawg/awg0.conf /etc/wireguard/awg0.conf 2>/dev/null || true
    systemctl enable awg-quick@awg0 2>/dev/null || true
    awg-quick down ${SERVER_AWG_NIC} 2>/dev/null || true
    awg-quick up /etc/amnezia/amneziawg/awg0.conf 2>/dev/null || true

    # ---------- 7. Web panel files (uses embedded fixed files) ----------
    info "Deploying web panel source files"
    install_web_panel_files

    # ---------- 8. Python venv ----------
    info "Creating Python venv + installing deps"
    cd /opt/awg-web
    python3 -m venv .venv
    source .venv/bin/activate
    pip install --upgrade pip
    pip install fastapi uvicorn python-multipart jinja2 paramiko aiofiles
    deactivate

    # ---------- 9. systemd service (WITH Go env fixes) ----------
    info "Writing systemd unit /etc/systemd/system/awg-web.service"
    cat > /etc/systemd/system/awg-web.service <<EOF
[Unit]
Description=AWG Web Panel
After=network.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/awg-web
ExecStart=/opt/awg-web/.venv/bin/uvicorn main:app --host 127.0.0.1 --port 8586 --log-level info
Restart=on-failure
RestartSec=5
Environment=PYTHONUNBUFFERED=1
Environment=PYTHONPATH=/opt/awg-web
Environment=PATH=/usr/local/go/bin:/usr/local/bin:/usr/bin:/bin
Environment=HOME=/root
Environment=GOPATH=/root/go
Environment=GOMODCACHE=/root/go/pkg/mod
Environment=GOFLAGS=-mod=mod

[Install]
WantedBy=multi-user.target
EOF

    # ---------- 10. nginx (self-signed, 8585 -> 8586) ----------
    info "Configuring nginx (self-signed cert on :8585)"
    mkdir -p /etc/nginx/ssl
    if [ -n "$DOMAIN" ]; then
        certbot certonly --nginx -d "$DOMAIN" --non-interactive --agree-tos -m admin@"$DOMAIN" || true
        CERT="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
        KEY="/etc/letsencrypt/live/$DOMAIN/privkey.pem"
    else
        openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
            -keyout /etc/nginx/ssl/awg-web.key -out /etc/nginx/ssl/awg-web.crt \
            -subj "/CN=${SERVER_PUB_IP}"
        CERT="/etc/nginx/ssl/awg-web.crt"
        KEY="/etc/nginx/ssl/awg-web.key"
    fi
    # basic auth
    apt-get install -y apache2-utils
    htpasswd -bc /etc/nginx/.htpasswd "$WEB_USER" "$WEB_PASS"
    cat > /etc/nginx/sites-available/awg-web <<EOF
server {
    listen 8585 ssl;
    server_name _;
    ssl_certificate $CERT;
    ssl_certificate_key $KEY;
    auth_basic "AWG Panel";
    auth_basic_user_file /etc/nginx/.htpasswd;
    location = /api/agents/heartbeat {
        auth_basic off;
        proxy_pass http://127.0.0.1:8586;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
    location / {
        proxy_pass http://127.0.0.1:8586;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
EOF
    ln -sf /etc/nginx/sites-available/awg-web /etc/nginx/sites-enabled/awg-web
    rm -f /etc/nginx/sites-enabled/default
    nginx -t
    systemctl restart nginx

    # ---------- 11. enable + start ----------
    systemctl daemon-reload
    systemctl enable awg-quick@awg0 2>/dev/null || true
    systemctl enable awg-web
    systemctl restart awg-web

    ok "Installation complete!"
    echo "Web panel: https://${SERVER_PUB_IP}:8585/"
    echo "Username: ${WEB_USER}"
    echo "Password: ${WEB_PASS}"
    echo "AWG port: ${SERVER_PORT}"
    echo "Subnet: ${SERVER_AWG_IPV4}/24, ${SERVER_AWG_IPV6}/64"
}

# ============================================================================
#  MAIN
# ============================================================================
export PATH=$PATH:/usr/local/go/bin

# Only auto-run menu when executed as a script (not when sourced for testing)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    # Check for root, virt, OS...
    initialCheck

    # Check if AmneziaWG is already installed
    if [[ -e "${AMNEZIAWG_DIR}/params" ]]; then
        loadParams
        manageMenu
    else
        installAmneziaWG
        loadParams
        manageMenu
    fi
fi
