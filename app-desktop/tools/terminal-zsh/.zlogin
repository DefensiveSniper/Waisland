ZDOTDIR="$WAI_USER_ZDOTDIR"
[[ -f "$ZDOTDIR/.zlogin" ]] && source "$ZDOTDIR/.zlogin"
WAI_USER_ZDOTDIR="$ZDOTDIR"
ZDOTDIR="$WAI_SHIM"

autoload -Uz add-zsh-hook add-zle-hook-widget
__wai_mark=$WAI_MARK __wai_full=
__wai_b64()  { builtin print -rn -- "$1" | /usr/bin/base64 | /usr/bin/tr -d '\n' }
__wai_line() { __wai_full=; builtin printf '\e]133;E;%s;%s\a' "$__wai_mark" "$(__wai_b64 "$BUFFER")" }
__wai_buf()  {
  if [[ -n $BUFFER ]]; then [[ -n $__wai_full ]] && return; elif (( PENDING )); then return; fi
  __wai_full=${BUFFER:+1}; builtin printf '\e]133;W;%s;%s\a' "$__wai_mark" "${__wai_full:-0}"
}
__wai_pre()  { builtin printf '\e]133;C;%s;%s\a' "$__wai_mark" "$(__wai_b64 "${1:-$3}")" }
__wai_post() { local s=$?; __wai_full=; builtin printf '\e]133;D;%s;%s;%s\a' "$__wai_mark" "$s" "$(__wai_b64 "$PWD")"; return $s }
add-zsh-hook preexec __wai_pre
add-zle-hook-widget line-finish __wai_line
add-zle-hook-widget line-init __wai_buf
add-zle-hook-widget line-pre-redraw __wai_buf
precmd_functions=(__wai_post $precmd_functions)
if [[ -n $WAI_NO_ZDOTDIR && $WAI_USER_ZDOTDIR == $HOME ]]; then unset ZDOTDIR; else ZDOTDIR=$WAI_USER_ZDOTDIR; fi
unset WAI_MARK WAI_SHIM WAI_USER_ZDOTDIR WAI_NO_ZDOTDIR
