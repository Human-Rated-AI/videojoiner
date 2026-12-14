#!/usr/bin/env bash

# Exit immediately if a command exits with a non-zero status
set -e

# ANSI Color Codes
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m' # No Color

# Default Option Flags
YES_MODE=0
VERBOSE_MODE=0

# Parse command line arguments
while [[ "$#" -gt 0 ]]; do
    case $1 in
        -y|--yes) 
            YES_MODE=1 
            ;;
        -v|--verbose) 
            VERBOSE_MODE=1 
            ;;
        -h|--help)
            echo "Usage: $0 [options]"
            echo "Options:"
            echo "  -y, --yes      Run without asking for confirmation."
            echo "  -v, --verbose  Show exact ffmpeg commands being executed."
            echo "  -h, --help     Show this help message."
            exit 0
            ;;
        *) 
            echo -e "${RED}Unknown parameter passed: $1${NC}"
            exit 1 
            ;;
    esac
    shift
done

# Gather all .mp4 and .mp3 files in alphabetical order
shopt -s nullglob
raw_mp4_files=( *.mp4 )
mp3_files=( *.mp3 )
shopt -u nullglob

OUTPUT_FILE="final_return_code_trailer.mp4"
TEMP_AUDIO="temp_combined_audio.mp3"

echo -e "${CYAN}Scanning and validating files...${NC}"

# Filter out output file and invalid files (images/broken formats)
mp4_files=()
for f in "${raw_mp4_files[@]}"; do
    if [[ "$f" == "$OUTPUT_FILE" ]]; then
        continue
    fi

    # Check the video codec
    codec=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 "$f" || true)
    
    # Check the duration
    dur=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$f" || true)

    # Skip if it's an image disguised as an mp4, or if the duration is missing
    if [[ "$codec" == "mjpeg" ]] || [[ "$codec" == "png" ]] || [[ "$codec" == "webp" ]]; then
        echo -e "${YELLOW}Skipping '$f': Detected static image codec ('$codec').${NC}"
        continue
    elif [[ -z "$dur" ]] || [[ "$dur" == "N/A" ]]; then
        echo -e "${YELLOW}Skipping '$f': Invalid format (No duration found).${NC}"
        continue
    fi

    mp4_files+=("$f")
done

# Ensure we still have video files after filtering
if [ ${#mp4_files[@]} -eq 0 ]; then
    echo -e "${RED}Error: No valid .mp4 video clips found in the current directory.${NC}"
    exit 1
fi

N_SEGMENTS=${#mp4_files[@]}
TOTAL_DUR=$(awk "BEGIN {print $N_SEGMENTS * 12}")
MAIN_FADE_ST=$(awk "BEGIN {print $TOTAL_DUR - 3}")

# Interactive Mode Confirmation
if [ $YES_MODE -eq 0 ]; then
    echo -e "\n${GREEN}Found ${N_SEGMENTS} valid video clips. Total video duration will be ${TOTAL_DUR}s.${NC}"
    echo -e "The following files will be included:"
    for f in "${mp4_files[@]}"; do
        echo "  - $f"
    done
    echo ""
    
    if [ ${#mp3_files[@]} -gt 0 ]; then
        echo -e "${GREEN}And the following audio files will be used as the main soundtrack:${NC}"
        for f in "${mp3_files[@]}"; do
            echo "  - $f"
        done
    else
        echo -e "${YELLOW}Warning: No .mp3 files found. The original video clip audio will be used exclusively.${NC}"
    fi
    echo ""
    read -p "Do you want to proceed? [y/N]: " confirm
    if [[ "$confirm" != [yY] && "$confirm" != [yY][eE][sS] ]]; then
        echo -e "${YELLOW}Operation aborted by user.${NC}"
        exit 0
    fi
fi

# Prepare the concatenated audio file if there are multiple mp3 files
MAIN_AUDIO=""
if [ ${#mp3_files[@]} -gt 1 ]; then
    rm -f concat_audio.txt
    for f in "${mp3_files[@]}"; do
        echo "file '$f'" >> concat_audio.txt
    done
    
    concat_audio_cmd=(ffmpeg -y -f concat -safe 0 -i concat_audio.txt -c copy "$TEMP_AUDIO")
    if [ $VERBOSE_MODE -eq 1 ]; then
        echo -e "${CYAN}+ ${concat_audio_cmd[*]}${NC}"
    fi
    "${concat_audio_cmd[@]}" 2>/dev/null || true
    rm -f concat_audio.txt
    MAIN_AUDIO="$TEMP_AUDIO"
elif [ ${#mp3_files[@]} -eq 1 ]; then
    MAIN_AUDIO="${mp3_files[0]}"
fi

# Build the main FFmpeg re-encode command
ffmpeg_cmd=(ffmpeg -y)
filter_v=""
concat_list=""
idx=0

echo -e "\n${GREEN}Building internal filtergraph to clamp clips to exactly 12.0s...${NC}"

for f in "${mp4_files[@]}"; do
    ffmpeg_cmd+=("-i" "$f")
    
    has_audio=$(ffprobe -v error -select_streams a -show_entries stream=codec_type -of default=noprint_wrappers=1:nokey=1 "$f" || true)
    
    # Video Filter: Scale -> Pad -> FPS -> Hard trim to 12s -> Apply fades
    v_filter="[${idx}:v]scale=1280:720:force_original_aspect_ratio=decrease,pad=1280:720:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=30,trim=duration=12,setpts=PTS-STARTPTS,fade=t=in:st=0:d=0.3,fade=t=out:st=11.7:d=0.3[v${idx}]; "
    
    # Audio Filter: Pad to infinity -> Hard trim to 12s -> Standardize format
    if [ -z "$has_audio" ]; then
        audio_filter="anullsrc=channel_layout=stereo:sample_rate=48000,atrim=duration=12,asetpts=PTS-STARTPTS[a${idx}]; "
    else
        audio_filter="[${idx}:a]apad,atrim=duration=12,asetpts=PTS-STARTPTS,aformat=sample_fmts=fltp:sample_rates=48000:channel_layouts=stereo[a${idx}]; "
    fi
    
    filter_v="${filter_v}${v_filter}${audio_filter}"
    concat_list="${concat_list}[v${idx}][a${idx}]"
    idx=$((idx + 1))
done

if [ -n "$MAIN_AUDIO" ]; then
    ffmpeg_cmd+=("-i" "$MAIN_AUDIO")
    AUDIO_IDX=$N_SEGMENTS
    
    filter_complex="${filter_v} ${concat_list} concat=n=${N_SEGMENTS}:v=1:a=1 [v_concat][a_concat]; "
    
    # Mix and apply dynamically calculated fade out to the epic music track
    filter_complex="${filter_complex} [a_concat]volume=0.25[a_low]; [${AUDIO_IDX}:a]volume=1.0,afade=t=out:st=${MAIN_FADE_ST}:d=3[a_main]; [a_low][a_main]amix=inputs=2:duration=first:normalize=0[a_final]"
    
    ffmpeg_cmd+=("-filter_complex" "$filter_complex" "-map" "[v_concat]" "-map" "[a_final]")
else
    filter_complex="${filter_v} ${concat_list} concat=n=${N_SEGMENTS}:v=1:a=1 [v_concat][a_final]"
    ffmpeg_cmd+=("-filter_complex" "$filter_complex" "-map" "[v_concat]" "-map" "[a_final]")
fi

# Apply output encoding settings using VideoToolbox
ffmpeg_cmd+=(
    "-c:v" "h264_videotoolbox"
    "-b:v" "10M"
    "-c:a" "aac"
    "-b:a" "192k"
    "-shortest"
    "$OUTPUT_FILE"
)

if [ $VERBOSE_MODE -eq 1 ]; then
    echo -e "${CYAN}Executing primary FFmpeg rendering command:${NC}"
    cmd_str=""
    for arg in "${ffmpeg_cmd[@]}"; do
        printf -v arg_quoted "%q" "$arg"
        cmd_str="$cmd_str $arg_quoted"
    done
    echo -e "${CYAN}${cmd_str}${NC}\n"
fi

echo -e "${GREEN}Starting cinematic trailer render...${NC}"

"${ffmpeg_cmd[@]}"

if [ -f "$TEMP_AUDIO" ]; then
    rm -f "$TEMP_AUDIO"
fi

echo -e "\n${GREEN}Render complete! Saved successfully as: $OUTPUT_FILE${NC}"