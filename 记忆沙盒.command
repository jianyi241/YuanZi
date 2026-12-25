#!/bin/bash
set -e
cd "$(dirname "$0")"
exec make sandbox-memory
