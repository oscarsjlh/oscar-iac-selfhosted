#!/bin/bash
# Author: Oscar
# Description: Automatically synchronize external subtitles using alass
#              (embedded text subtitle reference first, audio fallback).

set -u

export PATH="${HOME}/.local/bin:${PATH}"

MEDIA_DIRS=("/mnt/nas/media/anime-shows" "/mnt/nas/media/movies")

# Optional user overrides
if [[ -f "${HOME}/.config/alass-sync.env" ]]; then
	# shellcheck disable=SC1091
	source "${HOME}/.config/alass-sync.env"
fi
STATE_DIR="${ALASS_STATE_DIR:-${XDG_STATE_HOME:-${HOME}/.local/state}/alass-sync}"
STATE_FILE="${STATE_DIR}/synced.tsv"
LOCK_FILE="${STATE_DIR}/alass-sync.lock"
SPLIT_PENALTY="${ALASS_SPLIT_PENALTY:-7}"
DRY_RUN=0

if [[ "${1:-}" == "--dry-run" ]]; then
	DRY_RUN=1
fi

for cmd in alass ffmpeg ffprobe flock awk stat; do
	if ! command -v "$cmd" >/dev/null 2>&1; then
		echo "[error] Required command not found: ${cmd}" >&2
		exit 1
	fi
done

mkdir -p "$STATE_DIR"
touch "$STATE_FILE"

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
	echo "[skip] Another alass-sync instance is already running."
	exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Load already-synced subtitle metadata (path<TAB>mtime<TAB>size)
declare -A SYNCED_META
while IFS=$'\t' read -r path mtime size; do
	[[ -n "$path" ]] && SYNCED_META["$path"]="${mtime}:${size}"
done <"$STATE_FILE"

save_state() {
	local sub_path="$1"
	local mtime size
	mtime="$(stat -c '%Y' "$sub_path")" || return 0
	size="$(stat -c '%s' "$sub_path")" || return 0
	SYNCED_META["$sub_path"]="${mtime}:${size}"

	local tmp_state="${TMP_DIR}/synced.tsv"
	: >"$tmp_state"
	for k in "${!SYNCED_META[@]}"; do
		local entry_mtime="${SYNCED_META[$k]%%:*}"
		local entry_size="${SYNCED_META[$k]##*:}"
		printf '%s\t%s\t%s\n' "$k" "$entry_mtime" "$entry_size" >>"$tmp_state"
	done
	mv "$tmp_state" "$STATE_FILE"
}

find_matching_video() {
	local sub_path="$1"
	local dir base candidate
	dir="$(dirname "$sub_path")"
	base="$(basename "$sub_path")"

	# Remove subtitle extension (.srt, .ass, .ssa)
	base="${base%.*}"

	# Check exact stem first, then strip up to 3 dot-separated suffix tags (e.g. .es.forced.sdh)
	local stem="$base"
	for _ in 0 1 2 3; do
		for ext in mkv mp4 avi m4v webm; do
			candidate="${dir}/${stem}.${ext}"
			if [[ -f "$candidate" ]]; then
				printf '%s\n' "$candidate"
				return 0
			fi
		done
		if [[ "$stem" == *.* ]]; then
			stem="${stem%.*}"
		else
			break
		fi
	done

	return 1
}

find_reference_sub_stream() {
	local video_path="$1"
	# Returns "<stream_index>:<codec_name>" for the first text-based subtitle stream.
	ffprobe -v error -select_streams s \
		-show_entries stream=index,codec_name \
		-of csv=p=0 "$video_path" 2>/dev/null |
		awk -F',' '
			$2 == "ass" || $2 == "ssa" || $2 == "subrip" || $2 == "webvtt" || $2 == "mov_text" {
				print $1 ":" $2
				exit
			}
		'
}

sync_subtitle() {
	local sub_path="$1"
	local mtime size key
	mtime="$(stat -c '%Y' "$sub_path")" || return 0
	size="$(stat -c '%s' "$sub_path")" || return 0
	key="${mtime}:${size}"

	if [[ "${SYNCED_META[$sub_path]:-}" == "$key" ]]; then
		return 0
	fi

	local video_path
	if ! video_path="$(find_matching_video "$sub_path")"; then
		echo "[skip] No matching video found for: ${sub_path}"
		return 0
	fi

	local sub_ext="${sub_path##*.}"
	local tmp_out="${TMP_DIR}/output.${sub_ext}"
	local ref_info ref_stream ref_codec ref_ext tmp_ref synced=0 mode=""

	rm -f "$tmp_out"

	ref_info="$(find_reference_sub_stream "$video_path")"
	if [[ -n "$ref_info" ]]; then
		ref_stream="${ref_info%%:*}"
		ref_codec="${ref_info##*:}"
		if [[ "$ref_codec" == "ass" || "$ref_codec" == "ssa" ]]; then
			ref_ext="ass"
		else
			ref_ext="srt"
		fi
		tmp_ref="${TMP_DIR}/ref.${ref_ext}"
		rm -f "$tmp_ref"

		if [[ "$DRY_RUN" -eq 1 ]]; then
			echo "[dry-run] [ref-sub stream=${ref_stream}] ${sub_path} <- ${video_path}"
			return 0
		fi

		if ffmpeg -nostdin -v error -y -i "$video_path" -map "0:${ref_stream}" "$tmp_ref"; then
			if alass "$tmp_ref" "$sub_path" "$tmp_out" --split-penalty "$SPLIT_PENALTY"; then
				synced=1
				mode="ref-sub:${ref_stream}"
			else
				echo "[warn] Reference subtitle sync failed, falling back to audio: ${sub_path}"
			fi
		else
			echo "[warn] Failed to extract embedded subtitle stream ${ref_stream}, falling back to audio: ${sub_path}"
		fi
	fi

	if [[ "$synced" -eq 0 ]]; then
		if [[ "$DRY_RUN" -eq 1 ]]; then
			echo "[dry-run] [audio] ${sub_path} <- ${video_path}"
			return 0
		fi

		if alass "$video_path" "$sub_path" "$tmp_out" --split-penalty "$SPLIT_PENALTY"; then
			synced=1
			mode="audio"
		fi
	fi

	if [[ "$synced" -eq 1 && -s "$tmp_out" ]]; then
		chmod --reference="$sub_path" "$tmp_out" 2>/dev/null || true
		mv "$tmp_out" "$sub_path"
		save_state "$sub_path"
		echo "[ok] [${mode}] Synced: ${sub_path}"
		PROCESSED=$((PROCESSED + 1))
	else
		echo "[fail] Could not sync: ${sub_path}" >&2
		FAILED=$((FAILED + 1))
	fi
}

PROCESSED=0
FAILED=0

for dir in "${MEDIA_DIRS[@]}"; do
	if [[ ! -d "$dir" ]]; then
		echo "[skip] Directory does not exist: ${dir}"
		continue
	fi

	echo "[scan] Scanning ${dir}"
	while IFS= read -r -d '' sub_file; do
		sync_subtitle "$sub_file"
	done < <(find "$dir" -type f \( -iname '*.srt' -o -iname '*.ass' -o -iname '*.ssa' \) -print0)
done

echo "[done] Synced: ${PROCESSED}, Failed: ${FAILED}"
