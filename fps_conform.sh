#!/usr/bin/env bash

set -euo pipefail

USAGE="USAGE: ./fps_conform.sh [-f|--force] [folder] [framerate]\n  -f, --force = overwrite existing output files\n  [folder] = location of video files to be conformed\n  [framerate] = framerate to conform to (23.976, 24, 25)"

FORCE="false"
POSITIONAL=()
while (($# > 0)); do
	case "$1" in
	-f | --force)
		FORCE="true"
		shift
		;;
	-h | --help)
		echo -e "$USAGE"
		exit 0
		;;
	--)
		shift
		POSITIONAL+=("$@")
		break
		;;
	-*)
		echo "[ERROR] Unknown option: $1" >&2
		echo -e "$USAGE" >&2
		exit 1
		;;
	*)
		POSITIONAL+=("$1")
		shift
		;;
	esac
done

if ((${#POSITIONAL[@]} < 2)); then
	echo -e "$USAGE"
	exit 1
fi

# Folder parameter
FOLDER="${POSITIONAL[0]}"

# FPS parameter
FPS="${POSITIONAL[1]}"

if command -v srtshift; then
	SRTSHIFT="srtshift"
else
	SRTSHIFT="./srt/srtshift.pl"
fi

# Checking for valid first parameter
if [[ ! -d $FOLDER ]]; then
	echo "[ERROR] Please provide a valid folder!"
	echo -e "$USAGE"
	exit 1
fi

# Checking for valid second parameter
if [[ $FPS != "23.976" && $FPS != "24" && $FPS != "25" ]]; then
	echo -e "[ERROR] Please provide the framerate to conform to!\n        Valid options: 23.976, 24, 25"
	echo -e "$USAGE"
	exit 1
fi

# Setting output directory based on FPS
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
echo "Using temp folder $TMP_DIR"
VID_TMP="$TMP_DIR/vid_$FPS"
AUD_TMP="$TMP_DIR/aud_$FPS"
SUB_TMP="$TMP_DIR/sub_$FPS"

# Making output directories
mkdir -p "$VID_TMP"
mkdir -p "$AUD_TMP"
mkdir -p "$SUB_TMP"

# Folder for finished conversion
CONFORMED_DIR="$PWD/conformed"
mkdir -p "$CONFORMED_DIR"

MSG_ERROR=" ➥ [ERROR ]"
MSG_NOTICE=" ➥ [NOTICE]"

# mkvmerge exits 1 for warnings (output still written) and 2 for errors
function run_mkvmerge() {
	local status=0
	mkvmerge "$@" || status=$?
	if ((status > 1)); then
		return "$status"
	fi
}

# Convert video to desired FPS using mkvmerge
function CONVERT_VID() {
	echo "$MSG_NOTICE Starting video conversion"

	local vid_index
	local vid_codec

	# Get index and codec of video track
	vid_index=$(ffprobe -v error -of default=noprint_wrappers=1:nokey=1 -select_streams v:0 -show_entries stream=index "$1")
	vid_codec=$(ffprobe -v error -of default=noprint_wrappers=1:nokey=1 -select_streams v:0 -show_entries stream=codec_name "$1")

	# Alternate for weird-ass files
	# mkvmerge -q -o "$VID_TMP/$OUTPUT_FILE" --sync "0:0,25/24" -d "$vid_index" -A -S -T "$1"

	if [[ $vid_codec == "hevc" ]]; then
		local vui_tmp="$VID_TMP/vui_$OUTPUT_FILE"
		ffmpeg -y -v error -i "$1" -map 0:v:0 -c copy \
			-bsf:v "hevc_metadata=tick_rate=$FPS_RATIONAL:num_ticks_poc_diff_one=1" "$vui_tmp"
		run_mkvmerge -q -o "$VID_TMP/$OUTPUT_FILE" --default-duration "0:$FPS_OUT" -d 0 -A -S -T "$vui_tmp"
		rm -f "$vui_tmp"
	elif [[ $vid_codec == "h264" ]]; then
		run_mkvmerge -q -o "$VID_TMP/$OUTPUT_FILE" --default-duration "$vid_index:$FPS_OUT" \
			--fix-bitstream-timing-information "$vid_index:1" -d "$vid_index" -A -S -T "$1"
	else
		run_mkvmerge -q -o "$VID_TMP/$OUTPUT_FILE" --default-duration "$vid_index:$FPS_OUT" -d "$vid_index" -A -S -T "$1"
	fi
}

# Convert audio to desired length, compensating pitch
function CONVERT_AUD() {
	echo "$MSG_NOTICE Starting audio conversion"
	local aud_index=""
	local first_aud_index=""
	local idx
	local is_default
	local channels
	local layout
	local bitrate_kbps

	# Prefer the default audio stream, falling back to the first audio stream
	while IFS=, read -r idx is_default _; do
		if [[ -z $first_aud_index ]]; then
			first_aud_index="$idx"
		fi
		if [[ $is_default == "1" ]]; then
			aud_index="$idx"
			break
		fi
	done < <(ffprobe -v error -select_streams a -show_entries stream=index:stream_disposition=default -of csv=p=0 "$1")

	if [[ -z $aud_index ]]; then
		aud_index="$first_aud_index"
	fi

	AUDIO_LANG=$(ffprobe -v error -of default=noprint_wrappers=1:nokey=1 -select_streams "$aud_index" -show_entries stream_tags=language "$1")
	channels=$(ffprobe -show_entries stream=channels -select_streams "$aud_index" -of compact=p=0:nk=1 -v 0 "$1")
	bitrate_kbps=$((channels * 64))

	if [[ $channels == "8" ]]; then
		layout="7.1"
	elif [[ $channels == "6" ]]; then
		layout="5.1"
	else
		layout="stereo"
	fi

	ffmpeg -y -v error -i "$1" -map "0:$aud_index" -map_metadata -1 -c:a libopus -b:a "${bitrate_kbps}k" \
		-filter:a "atempo=$TEMPO,aformat=channel_layouts=$layout" -vn "$AUD_TMP/$OUTPUT_FILE"
}

# Convert subtitles to desired length
function CONVERT_SUB() {
	echo "$MSG_NOTICE Starting subtitle conversion"

	# Get subtitle language
	SUBTITLE_LANG=$(ffprobe -v error -of default=noprint_wrappers=1:nokey=1 -select_streams s:0 -show_entries stream_tags=language "$1")

	# Extract subtitle file if necessary, perform FPS change
	if [[ ! -s $SUBTITLE_EXT ]]; then
		echo "$MSG_NOTICE Using embedded subtitles"
		ffmpeg -y -v error -i "$1" -map 0:s:0 "$SUB_TMP/${OUTPUT_FILE}_original.srt"
		"$SRTSHIFT" "${FPS_IN}-${FPS}" "${SUB_TMP}/${OUTPUT_FILE}_original.srt" "${SUB_TMP}/${OUTPUT_FILE%.mkv}.srt" >"$SUB_TMP"/perl.log 2>&1
	else
		echo "$MSG_NOTICE Using external subtitles"
		"$SRTSHIFT" "${FPS_IN}-${FPS}" "$SUBTITLE_EXT" "${SUB_TMP}/${OUTPUT_FILE%.mkv}.srt" >"$SUB_TMP"/perl.log 2>&1
	fi

}

function MUX() {
	echo "$MSG_NOTICE Starting muxing"
	local mkvmerge_args=(-q -o "$CONFORMED_DIR/$OUTPUT_FILE" "$VID_TMP/$OUTPUT_FILE")

	if [[ -n $AUDIO_LANG ]]; then
		mkvmerge_args+=(--language "0:$AUDIO_LANG")
	fi
	mkvmerge_args+=("$AUD_TMP/$OUTPUT_FILE")

	if [[ $SUBTITLE_TYPE == "srt" || $SUBTITLE_TYPE == "subrip" || -s $SUBTITLE_EXT ]]; then
		if [[ -n $SUBTITLE_LANG ]]; then
			mkvmerge_args+=(--language "0:$SUBTITLE_LANG")
		fi
		mkvmerge_args+=("$SUB_TMP/${OUTPUT_FILE%.mkv}.srt")
	fi

	run_mkvmerge "${mkvmerge_args[@]}"
}

# Loop to convert all files with mkv extension in current directory
for INPUT_FILE in "$FOLDER"/*.mkv; do
	echo "FILE: $INPUT_FILE"

	# Get basename of file
	INTPUT_WITHOUT_PATH="${INPUT_FILE##*/}"
	OUTPUT_FILE="${INTPUT_WITHOUT_PATH%.mkv}-conformed.mkv"

	# Get framerate of input file to make calculate conversion
	FPS_IN=$(ffprobe -v error -of default=noprint_wrappers=1:nokey=1 -select_streams v:0 -show_entries stream=r_frame_rate "$INPUT_FILE")

	# Check if there are subtitles embedded and if so what type
	SUBTITLE_TYPE=$(ffprobe -v error -of default=noprint_wrappers=1:nokey=1 -select_streams s:0 -show_entries stream=codec_name "$INPUT_FILE")

	# Check for external subtitles if there are none embedded
	if [[ -z $SUBTITLE_TYPE ]]; then
		SUBTITLE_EXT=$(printf '%s' "$(dirname "$INPUT_FILE")" && printf '/' && printf '%s' "$(basename "$INPUT_FILE" .mkv)" && printf .srt)
	else
		SUBTITLE_EXT=""
	fi

	# Error for same input and output FPS
	ERR_NO_ACTION="$MSG_NOTICE Taking no action, FPS would be unchanged or is unsupported"

	# Error for unsupported framerate
	ERR_UNSUPPORTED="$MSG_ERROR Framerate not supported: $FPS_IN"

	# By default take action
	PASS="false"

	# Determine action, tempo
	if [[ $FPS_IN == "24000/1001" ]]; then
		FPS_IN="23.976"
		if [[ $FPS == "25" ]]; then
			FPS_OUT="25p"
			FPS_RATIONAL="25/1"
			TEMPO="1.042708333"
			echo "$MSG_NOTICE Converting from ${FPS_IN}fps to ${FPS}fps"
		else
			echo -e "$ERR_NO_ACTION"
			PASS="true"
		fi
	elif [[ $FPS_IN == "24/1" ]]; then
		FPS_IN="24"
		if [[ $FPS == "25" ]]; then
			FPS_OUT="25p"
			FPS_RATIONAL="25/1"
			TEMPO="1.041666667"
			echo "$MSG_NOTICE Converting from ${FPS_IN}fps to ${FPS}fps"
		else
			echo -e "$ERR_NO_ACTION"
			PASS="true"
		fi
	elif [[ $FPS_IN == "25/1" ]]; then
		FPS_IN="25"
		if [[ $FPS == "24" ]]; then
			FPS_OUT="24p"
			FPS_RATIONAL="24/1"
			TEMPO="0.96"
			echo "$MSG_NOTICE Converting from ${FPS_IN}fps to ${FPS}fps"
		elif [[ $FPS == "23.976" ]]; then
			FPS_OUT="24000/1001p"
			FPS_RATIONAL="24000/1001"
			TEMPO="0.959040959"
			echo "$MSG_NOTICE Converting from ${FPS_IN}fps to ${FPS}fps"
		else
			echo -e "$ERR_NO_ACTION"
			PASS="true"
		fi
	else
		echo "$ERR_UNSUPPORTED"
		PASS="true"
	fi

	# Do conversion for files not set to pass
	if [[ $PASS != "true" ]]; then
		OUTPUT_PATH="$CONFORMED_DIR/$OUTPUT_FILE"
		if [[ -e $OUTPUT_PATH || -L $OUTPUT_PATH ]]; then
			if [[ $FORCE != "true" ]]; then
				echo "$MSG_ERROR Refusing to overwrite existing file: $OUTPUT_PATH (use -f/--force to overwrite)" >&2
				exit 1
			fi
			if [[ -L $OUTPUT_PATH ]]; then
				rm -f "$OUTPUT_PATH"
			fi
		fi

		CONVERT_VID "$INPUT_FILE"
		CONVERT_AUD "$INPUT_FILE"
		if [[ $SUBTITLE_TYPE == "srt" || $SUBTITLE_TYPE == "subrip" || -s $SUBTITLE_EXT ]]; then
			CONVERT_SUB "$INPUT_FILE"
		else
			echo "$MSG_NOTICE No SRT subtitles found"
		fi
		MUX

		# Delete intermediary files to save space
		rm -f "$VID_TMP/$OUTPUT_FILE"
		rm -f "$AUD_TMP/$OUTPUT_FILE"
		rm -f "$SUB_TMP/${OUTPUT_FILE%.mkv}.srt"
	fi
done

echo "Successfully conformed! Files written to $CONFORMED_DIR"
