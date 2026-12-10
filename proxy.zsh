proxy_on() {
  export HTTP_PROXY='http://127.0.0.1:17890'
  export HTTPS_PROXY="$HTTP_PROXY" ALL_PROXY="$HTTP_PROXY"
  export http_proxy="$HTTP_PROXY" https_proxy="$HTTP_PROXY" all_proxy="$HTTP_PROXY"
  export NO_PROXY="${NO_PROXY:-${no_proxy:-localhost,127.0.0.1,::1,.local}}"
  export no_proxy="$NO_PROXY"
}

proxy_off() {
  unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy
}
