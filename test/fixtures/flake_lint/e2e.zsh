emulate -R zsh
sleep 2
tmux new-session -d
tmux -L mine new-session -d
tmux-done mine
until tmux -L mine capture-pane -p | grep -q ready; do :; done
until tmux -L mine capture-pane -p | grep -q ready && (( tries++ < 50 )); do :; done
f=/tmp/out
