#!/bin/bash
minikube start \
--profile=multitenant \
--nodes=3 \
--cni=false \
--driver=docker \
--kubernetes-version=v1.32.0 \
--cpus=2 \
--memory=4096 \
--host-dns-resolver=false \


