#!/bin/bash
echo_green(){
  local NORMAL="\e[0m"
  local GREEN="\e[1;32m"

  echo -e "$GREEN$*$NORMAL"
}

echo_red(){
  local NORMAL="\e[0m"
  local RED="\e[1;31m"

  echo -e "$RED$*$NORMAL"
}

echo_yellow(){
  local NORMAL="\e[0m"
  local YELLOW="\e[1;33m"

  echo -e "$YELLOW$*$NORMAL"
}

error_msg()
{
  local msg=$1
  echo_red "******* \nERROR: ${msg}\n*******"; exit 1;
}

success_msg()
{
  local msg=$1
  echo_green "******* \nINFO: ${msg}\n*******"; exit 0;
}
