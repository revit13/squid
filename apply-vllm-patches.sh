#!/bin/bash
# Script to apply SSL Bump patches to vLLM deployments
# This configures vLLM pods to trust Squid's CA certificate and use the proxy

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Deployment names
ENCODE_DEPLOYMENT="ms-e-dp-disaggregation-llm-d-modelservice-encode"
PREFILL_DECODE_DEPLOYMENT="ms-e-dp-disaggregation-llm-d-modelservice-prefill-decode"

echo "=========================================="
echo "vLLM SSL Bump Configuration Script"
echo "=========================================="
echo ""

# Function to check if deployment exists
check_deployment() {
    local deployment=$1
    if kubectl get deployment "$deployment" &> /dev/null; then
        echo -e "${GREEN}✓${NC} Found deployment: $deployment"
        return 0
    else
        echo -e "${RED}✗${NC} Deployment not found: $deployment"
        return 1
    fi
}

# Function to check if secret exists
check_secret() {
    local secret=$1
    if kubectl get secret "$secret" &> /dev/null; then
        echo -e "${GREEN}✓${NC} Found secret: $secret"
        return 0
    else
        echo -e "${RED}✗${NC} Secret not found: $secret"
        return 1
    fi
}

# Function to apply patch
apply_patch() {
    local deployment=$1
    echo ""
    echo "Applying patch to: $deployment"
    echo "---"
    
    if kubectl patch deployment "$deployment" --patch-file vllm-ssl-bump-patch.yaml; then
        echo -e "${GREEN}✓${NC} Patch applied successfully to $deployment"
        
        # Wait for rollout
        echo "Waiting for rollout to complete..."
        if kubectl rollout status deployment "$deployment" --timeout=300s; then
            echo -e "${GREEN}✓${NC} Rollout completed for $deployment"
        else
            echo -e "${YELLOW}⚠${NC} Rollout timeout for $deployment (may still be in progress)"
        fi
    else
        echo -e "${RED}✗${NC} Failed to apply patch to $deployment"
        return 1
    fi
}

# Function to verify patch
verify_patch() {
    local deployment=$1
    echo ""
    echo "Verifying patch for: $deployment"
    echo "---"
    
    # Get pod name
    local pod=$(kubectl get pod -l app="$deployment" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
    
    if [ -z "$pod" ]; then
        echo -e "${YELLOW}⚠${NC} No pods found for $deployment yet"
        return 1
    fi
    
    echo "Pod: $pod"
    
    # Check if init container ran
    echo -n "Checking init container... "
    if kubectl get pod "$pod" -o jsonpath='{.status.initContainerStatuses[?(@.name=="install-squid-ca-cert")].state.terminated.reason}' | grep -q "Completed"; then
        echo -e "${GREEN}✓${NC}"
    else
        echo -e "${RED}✗${NC}"
    fi
    
    # Check proxy environment variables
    echo -n "Checking proxy env vars... "
    if kubectl exec "$pod" -- env | grep -q "HTTP_PROXY=http://squid-service:8080"; then
        echo -e "${GREEN}✓${NC}"
    else
        echo -e "${RED}✗${NC}"
    fi
    
    # Check CA certificate
    echo -n "Checking CA certificate... "
    if kubectl exec "$pod" -- ls /etc/ssl/certs/squid-proxy-ca.crt &> /dev/null; then
        echo -e "${GREEN}✓${NC}"
    else
        echo -e "${RED}✗${NC}"
    fi
    
    # Test HTTPS connection through proxy
    echo -n "Testing HTTPS through proxy... "
    if kubectl exec "$pod" -- curl -s -o /dev/null -w "%{http_code}" https://huggingface.co | grep -q "200"; then
        echo -e "${GREEN}✓${NC}"
    else
        echo -e "${YELLOW}⚠${NC} (may need time to initialize)"
    fi
}

# Main execution
echo "Step 1: Checking prerequisites"
echo "---"

# Check if kubectl is available
if ! command -v kubectl &> /dev/null; then
    echo -e "${RED}✗${NC} kubectl not found. Please install kubectl."
    exit 1
fi
echo -e "${GREEN}✓${NC} kubectl is available"

# Check if patch file exists
if [ ! -f "vllm-ssl-bump-patch.yaml" ]; then
    echo -e "${RED}✗${NC} Patch file not found: vllm-ssl-bump-patch.yaml"
    exit 1
fi
echo -e "${GREEN}✓${NC} Patch file found"

# Check if secret exists
if ! check_secret "squid-ca-public-cert"; then
    echo -e "${RED}ERROR:${NC} Required secret 'squid-ca-public-cert' not found"
    echo "Please create it first:"
    echo "  kubectl create secret generic squid-ca-public-cert --from-file=squid-ca-cert.pem"
    exit 1
fi

# Check if Squid service exists
if ! kubectl get service squid-service &> /dev/null; then
    echo -e "${YELLOW}⚠${NC} Squid service 'squid-service' not found"
    echo "Make sure Squid proxy is deployed before applying patches"
    read -p "Continue anyway? (y/N) " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        exit 1
    fi
fi

echo ""
echo "Step 2: Checking deployments"
echo "---"

ENCODE_EXISTS=false
PREFILL_DECODE_EXISTS=false

if check_deployment "$ENCODE_DEPLOYMENT"; then
    ENCODE_EXISTS=true
fi

if check_deployment "$PREFILL_DECODE_DEPLOYMENT"; then
    PREFILL_DECODE_EXISTS=true
fi

if [ "$ENCODE_EXISTS" = false ] && [ "$PREFILL_DECODE_EXISTS" = false ]; then
    echo -e "${RED}ERROR:${NC} No target deployments found"
    exit 1
fi

echo ""
echo "Step 3: Applying patches"
echo "---"

FAILED=false

if [ "$ENCODE_EXISTS" = true ]; then
    if ! apply_patch "$ENCODE_DEPLOYMENT"; then
        FAILED=true
    fi
fi

if [ "$PREFILL_DECODE_EXISTS" = true ]; then
    if ! apply_patch "$PREFILL_DECODE_DEPLOYMENT"; then
        FAILED=true
    fi
fi

if [ "$FAILED" = true ]; then
    echo ""
    echo -e "${RED}Some patches failed to apply${NC}"
    exit 1
fi

echo ""
echo "Step 4: Verifying patches"
echo "---"
echo "Waiting 30 seconds for pods to start..."
sleep 30

if [ "$ENCODE_EXISTS" = true ]; then
    verify_patch "$ENCODE_DEPLOYMENT"
fi

if [ "$PREFILL_DECODE_EXISTS" = true ]; then
    verify_patch "$PREFILL_DECODE_DEPLOYMENT"
fi

echo ""
echo "=========================================="
echo -e "${GREEN}Patch application complete!${NC}"
echo "=========================================="
echo ""
echo "Next steps:"
echo "1. Monitor pod logs:"
echo "   kubectl logs -l app=$ENCODE_DEPLOYMENT -f"
echo ""
echo "2. Check Squid cache hits:"
echo "   kubectl logs -l app=squid-proxy | grep TCP_HIT"
echo ""
echo "3. Test model download:"
echo "   # Downloads should now go through Squid proxy"
echo ""

# Made with Bob
