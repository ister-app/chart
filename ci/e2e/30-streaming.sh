# Scenario: HLS streaming with a real transcode.
#
# Fetches the master playlist for a movie with a stream token, follows it to a variant
# playlist and downloads a segment from late in the file and then the first one — which forces
# ffmpeg to actually transcode inside the cluster, starting somewhere other than the
# beginning. Runs after the scan scenario so it does not compete with ffprobe for the node's
# CPUs.

echo "--> Creating a stream token"
stream_token=$(gql 'mutation { createStreamToken { token } }' | jq -r '.data.createStreamToken.token // empty')
[ -n "$stream_token" ] || fail "createStreamToken returned no token"

echo "--> Picking a movie's media file"
MOVIE_MEDIA_FILE_ID=$(pick_movie 0 | cut -f2)
[ -n "$MOVIE_MEDIA_FILE_ID" ] || fail "no movie media file found"
export MOVIE_MEDIA_FILE_ID
echo "    mediaFileId: $MOVIE_MEDIA_FILE_ID"

# The server generates the playlists on the first request and holds the request until they
# exist, which on a busy runner (the scan's per-file analysis is still running) can exceed
# its own wait and come back as a 5xx. Poll rather than fail on the first answer; the
# ingress variants of the e2e run this scenario straight after the scan.
echo "--> Fetching the master playlist (up to ${MASTER_TIMEOUT_SECONDS:-300}s)"
fetch_master() {
  master=$(api_curl "$API/hls/$MOVIE_MEDIA_FILE_ID/master.m3u8?token=$stream_token" 2>/dev/null) || return 1
  echo "$master" | head -1 | grep -q '#EXTM3U'
}
poll_until "${MASTER_TIMEOUT_SECONDS:-300}" "master playlist" fetch_master

# The master playlist references variant playlists; their URIs already carry ?token=.
variant_path=$(echo "$master" | grep -v '^#' | grep '\.m3u8' | head -1)
[ -n "$variant_path" ] || fail "no variant playlist in master: $master"
echo "    variant: $variant_path"

# Playlist URIs are relative to the master playlist's directory.
hls_url() { # path-or-uri
  case "$1" in
    http*) echo "$1" ;;
    *) echo "$API/hls/$MOVIE_MEDIA_FILE_ID/$1" ;;
  esac
}

# A segment is "real" when it starts with 0x47 (71), the MPEG-TS sync byte: transcoded
# video, not an error page.
fetch_segment() { # which: "first" | "late"
  variant=$(api_curl "$(hls_url "$variant_path")") || return 1
  segments=$(echo "$variant" | grep -v '^#' | grep '\.ts')
  [ -n "$segments" ] || { echo "    no segment in variant playlist yet"; return 1; }
  count=$(echo "$segments" | wc -l)
  case "$1" in
    first) segment_path=$(echo "$segments" | head -1) ;;
    # Two thirds in, and never the very last one (that one may be a sliver).
    late)  segment_path=$(echo "$segments" | sed -n "$(( (count * 2 + 2) / 3 ))p") ;;
  esac
  seg_file="${TMPDIR:-/tmp}/ister-e2e-segment-$1.ts"
  api_curl -o "$seg_file" "$(hls_url "$segment_path")" || return 1
  size=$(stat -c%s "$seg_file")
  first_byte=$(head -c1 "$seg_file" | od -An -tu1 | tr -d ' ')
  echo "    segment ($1 of $count): $segment_path size=$size first_byte=$first_byte"
  [ "$size" -gt 0 ] && [ "$first_byte" = "71" ]
}
late_segment_plays() { fetch_segment late; }
first_segment_plays() { fetch_segment first; }

# What a viewer who resumes does: the first segment asked for lies well into the file,
# on a cold cache. The server starts a transcode at that segment; the part before it is
# produced when somebody asks for it — which the next step does.
echo "--> Waiting for a segment two thirds into the file, on a cold cache (up to ${TRANSCODE_TIMEOUT_SECONDS:-180}s)"
poll_until "${TRANSCODE_TIMEOUT_SECONDS:-180}" "HLS segment from halfway the file" late_segment_plays

echo "--> Then the first segment, which lies before the part that was produced (up to ${TRANSCODE_TIMEOUT_SECONDS:-180}s)"
poll_until "${TRANSCODE_TIMEOUT_SECONDS:-180}" "first transcoded HLS segment" first_segment_plays

echo "--> Streaming scenario passed"
