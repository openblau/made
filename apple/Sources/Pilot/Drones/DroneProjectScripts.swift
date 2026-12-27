// MARK: - Commands on the Drone

extension DroneProjectSync {
    /// Shell text for the Drone. `.git/blau-synced` names the commit the copy
    /// was last made from and exists only while the copy is complete, so a
    /// half-written copy can never be read as deleted files.
    enum Script {
        private static func prelude(_ folder: String) -> String {
            """
            F=\(DroneShellCommand.quoted(folder))
            export GIT_LFS_SKIP_SMUDGE=1 GIT_TERMINAL_PROMPT=0 LC_ALL=C
            export GIT_AUTHOR_NAME=Pilot GIT_AUTHOR_EMAIL=pilot@localhost GIT_COMMITTER_NAME=Pilot GIT_COMMITTER_EMAIL=pilot@localhost
            G='git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c gc.auto=0 -c advice.addEmbeddedRepo=false'

            """
        }

        /// Prints the tree of everything in the copy that Git does not ignore.
        /// Its own index still lists every file that was sent.
        private static let tree = """
            tree() {
              rm -f .git/blau-index.lock
              GIT_INDEX_FILE="$PWD/.git/blau-index" $G add -A -- . && GIT_INDEX_FILE="$PWD/.git/blau-index" $G write-tree
            }

            """

        /// Creates the copy's repository if needed and lists what is in it,
        /// including batches from a push that was interrupted.
        static func objects(folder: String) -> String {
            prelude(folder) + """
            mkdir -p "$F" && cd "$F" && { [ -d .git ] || git init -q >/dev/null; } || exit 1
            # Left behind by batches that did not arrive completely.
            rm -f .git/objects/pack/tmp_*
            $G cat-file --batch-all-objects --unordered --buffer --batch-check='%(objectname)'
            """
        }

        /// Stores the pack on stdin. Nothing uses it before `checkOut`.
        static func receive(folder: String, isLoose: Bool) -> String {
            prelude(folder) + "cd \"$F\" && $G \(isLoose ? "unpack-objects -q" : "index-pack --stdin") >/dev/null && echo ok"
        }

        static func synced(folder: String) -> String {
            prelude(folder) + "cat \"$F/.git/blau-synced\" 2>/dev/null"
        }

        static func checkOut(folder: String, commit: String, parent: String?, branch: String, newCommits: [String] = []) -> String {
            prelude(folder) + tree + """
            cd "$F" || exit 1
            exec 2>&1
            C='\(newCommits.joined(separator: " "))'
            if [ -n "$C" ]; then
              # History that was not sent ends at the oldest commits that were.
              M=$($G rev-list --no-walk=unsorted --parents $C | tr ' ' '\\n' | $G cat-file --batch-check | sed -n 's/ missing$//p')
              if [ -n "$M" ]; then
                { cat .git/shallow 2>/dev/null
                  $G rev-list --no-walk=unsorted --parents $C | awk -v m="$(echo $M)" 'BEGIN {n = split(m, a, " "); for (i = 1; i <= n; i++) x[a[i]] = 1}
                    {for (i = 2; i <= NF; i++) if ($i in x) {print $1; next}}'
                } | sort -u >.git/blau-shallow && mv -f .git/blau-shallow .git/shallow || exit 1
              fi
            fi
            $G update-ref refs/blau/sent \(commit) || { echo 'The project did not arrive.'; exit 1; }
            rm -f .git/blau-synced
            GIT_INDEX_FILE="$PWD/.git/blau-index" $G -c checkout.workers=0 read-tree --reset -u \(commit) || exit 1
            P=\(parent ?? "")
            B=\(DroneShellCommand.quoted(branch))
            if [ -n "$P" ] && [ "$(cat .git/blau-head 2>/dev/null)" != "$P" ]; then
              ! $G rev-parse -q --verify HEAD >/dev/null || $G update-ref refs/blau/previous-head HEAD
              if [ -n "$B" ]; then
                $G symbolic-ref HEAD "refs/heads/$B" && $G update-ref "refs/heads/$B" "$P" || exit 1
              else
                $G update-ref --no-deref HEAD "$P" || exit 1
              fi
              rm -f .git/index.lock
              $G read-tree "$P" && printf %s "$P" >.git/blau-head || exit 1
              $G update-index -q --refresh >/dev/null
            fi
            printf %s \(commit) >.git/blau-synced
            echo ok \(commit)
            """
        }

        static func snapshot(folder: String, withHistory: Bool) -> String {
            prelude(folder) + tree + """
            exec 2>&1
            cd "$F" 2>/dev/null && [ -s .git/blau-synced ] || { echo none; exit 0; }
            t=$(tree) || { echo "$t"; exit 1; }
            h=\(withHistory ? "$($G rev-parse -q --verify HEAD)" : "")
            synced=$(cat .git/blau-synced) || exit 1
            c=$($G rev-parse -q --verify refs/blau/result) || c=$synced
            if [ "$($G rev-parse "$c^{tree}" 2>/dev/null)" != "$t" ] || [ "$($G show -s --format=%P "$c" 2>/dev/null)" != "$h" ]; then
              c=$($G commit-tree "$t" ${h:+-p "$h"} -m 'Drone snapshot') || exit 1
            fi
            $G update-ref refs/blau/result "$c" || exit 1
            echo ok "$c" "$t" "${h:--}" "$synced"
            """
        }

        static func serve(folder: String) -> String {
            prelude(folder) + "exec $G -c pack.window=0 -c pack.compression=1 -c transfer.hideRefs=refs -c 'transfer.hideRefs=!refs/blau/result' upload-pack \"$F\""
        }

        static func remove(folder: String, tree expected: String, head: String?) -> String {
            prelude(folder) + tree + """
            [ ! -L "$F" ] && [ -s "$F/.git/blau-synced" ] || exit 1
            ( cd "$F" && [ "$(tree)" = \(expected) ] && [ "$($G rev-parse -q --verify HEAD)" = "\(head ?? "")" ] ) || {
              echo 'The copy has changes that are not on this Mac.'; exit 1
            }
            rm -rf -- "$F" && echo ok
            """
        }

        /// Bounded idle object-store compaction on a Drone project copy.
        static func maintenance(folder: String) -> String {
            prelude(folder) + """
            [ ! -L "$F" ] && cd "$F" 2>/dev/null && [ -d .git ] || exit 0
            rm -f .git/objects/pack/tmp_*
            M='git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c gc.auto=256 -c gc.autoPackLimit=16'
            $M maintenance run --auto --quiet 2>/dev/null || $M gc --auto --quiet 2>/dev/null || true
            echo ok
            """
        }
    }
}
