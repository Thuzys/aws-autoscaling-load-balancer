#!/bin/bash

source config.sh

aws ec2 deregister-image --image-id $(cat image.id)
aws ec2 deregister-image --image-id $(cat lb-image.id)
