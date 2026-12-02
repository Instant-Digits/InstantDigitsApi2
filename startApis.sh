#!/bin/bash

# Navigate to the project directory
cd /home/ubuntu/InstantDigits/Apis

# Activate the virtual environment
source venv/bin/activate

# Kill any existing uvicorn processes for THIS app only (by port)
pkill -f '[u]vicorn([[:space:]]|.*[[:space:]])--port[[:space:]]+8085([[:space:]]|$)' || true

# Start FastAPI with uvicorn in background using nohup
nohup uvicorn App:digitsApis --host 127.0.0.1 --port 8085 --workers 4 --log-level info > uvicorn.log 2>&1 &


# Print the process IDs for debugging
echo "Uvicorn PID: $!"
