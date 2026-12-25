set -eu
double() {
  local n=$1
  echo $((n * 2))
}
answer=$(double 21)
echo "$answer"
